# lib/vmGate.nix
# SPDX-License-Identifier: MIT
#
# The machine QEMU/KVM boot gate (B) for a written rescue slot or slot
# image: it builds a throwaway GPT disk in the caller's work directory --
# a FAT ESP carrying the destined UKI at the removable-media fallback
# path (`EFI/BOOT/BOOTX64.EFI`, so a fresh OVMF vars store boots it with
# no NVRAM entries), one slot partition labelled with the slot's
# PARTLABEL holding a byte copy of the slot, and, when a vault image is
# supplied, one vault partition -- boots that disk under OVMF, and
# passes only when the rescue's ready line for the exact release digest
# (and slot label) appears on the serial log before the timeout.
#
# The gate is generic rescue deployment logic. The only site values are
# arguments: `readyLine` is the consumer module's own ready marker (the
# generic default `NIXRESCUE-READY` suits the example; a consumer whose
# rescue module prints a different marker passes that marker here -- no
# fleet string is baked in), and `expectedKernel`, when set, makes
# ISO/image mode (`--slot-image`) additionally require the guest kernel
# banner to name exactly that kernel release (the text `uname -r`
# reports); when null the kernel check is skipped. Vault images are
# produced by the consumer's own tooling and passed in with `--vault`;
# this builder never makes one. A remote host, when wanted, is supplied
# by the consumer with `--remote` (see below); no host or address is
# baked into this tool.
#
# This is the tool `lib.mkReconciler`'s `selfTest.vmTest.command`
# contract expects: the reconciler's VM tool invokes it with
# `--release <digest> --size <bytes> --device <slot> --label <partlabel>
# --uki <staged UKI> --work <dir> --timeout <sec>` (plus `--vault <file>`
# on an atomic medium). A consumer passes this tool as that command.
#
# Modes and exit codes:
#   slot mode   `--device <block device>` (bytes are copied out of the
#               device, `--size` of them), or image mode
#               `--slot-image <file>` (a raw slot image file whose byte
#               size must equal `--size`); exactly one is required.
#   exits       0 = the ready line for this release was seen (image
#               mode: and the expected kernel, when configured);
#               1 = boot finished or timed out without it, a kernel
#               mismatch, or an operational failure (disk build, QEMU,
#               the remote leg);
#               2 = usage/argument validation, `--help` included.
#
# `--remote <host>` runs the gate on another host: the gate closure is
# copied with `nix copy --to ssh://<host>`, the UKI, slot image and
# optional vault are copied there with scp into a scratch directory,
# and the gate runs itself there with `--local` (which forces local
# execution). The remote exit code is propagated (an ssh transport
# failure, 255, becomes 1). The host must accept nix store copies over
# ssh and provide QEMU/KVM and OVMF through the copied closure.
#
# The package is x86_64-linux in this flake (see flake.nix): the OVMF
# firmware paths baked in below are the x86_64 ones. A consumer on
# another architecture calls `lib.mkVmGate` with its own `pkgs`.
{ pkgs
, readyLine ? "NIXRESCUE-READY"
, expectedKernel ? null
, vaultLabel ? "nixvault"
}:

let
  escape = pkgs.lib.escapeShellArg;
  ovmfCode = "${pkgs.OVMF.fd}/FV/OVMF_CODE.fd";
  ovmfVars = "${pkgs.OVMF.fd}/FV/OVMF_VARS.fd";
in
assert pkgs.lib.assertMsg (readyLine != "")
  "nixrescue.mkVmGate: readyLine must not be empty";
assert pkgs.lib.assertMsg (builtins.match "[A-Za-z0-9._-]+" vaultLabel != null)
  "nixrescue.mkVmGate: vaultLabel must be a plain partition label name";
pkgs.writeShellApplication {
  name = "nixrescue-vm-gate";
  runtimeInputs = [
    pkgs.coreutils
    pkgs.util-linux
    pkgs.gnugrep
    pkgs.gptfdisk
    pkgs.dosfstools
    pkgs.mtools
    pkgs.qemu_kvm
    pkgs.openssh
    pkgs.cryptsetup
    pkgs.f2fs-tools
    pkgs.nix
  ];
  text = ''
    set -euo pipefail

    # The optional KVM flag below is word-split on purpose (it is either
    # "-enable-kvm" or empty).
    # shellcheck disable=SC2086
    ready_line=${escape readyLine}
    expected_kernel=${escape (if expectedKernel == null then "" else expectedKernel)}
    vault_label=${escape vaultLabel}
    ovmf_code=${escape ovmfCode}
    ovmf_vars_template=${escape ovmfVars}

    log() { printf 'nixrescue-vm-gate: %s\n' "$*" >&2; }

    usage() {
      cat >&2 <<'EOF'
    usage: nixrescue-vm-gate --release <sha256> --size <bytes> --label <partlabel> \
      --uki <file> --work <dir> (--device <block device> | --slot-image <file>) \
      [--vault <file>] [--remote <host>] [--local] [--no-kernel-check] [--timeout <seconds>]
      --release   release image SHA-256 (64 hexadecimal characters)
      --size      release image size in bytes (positive integer)
      --label     slot PARTLABEL the guest must resolve
      --uki       destined UKI to boot from the ESP fallback path
      --work      scratch directory for the temporary disk and serial log
      --device    slot block device, copied read-only (slot mode)
      --slot-image  raw slot image file, sized exactly --size (image mode)
      --vault     consumer-made vault image, attached as the vaultlabel partition
      --remote    run the gate on this host over ssh (consumer supplied)
      --local     force local execution (used by the remote leg itself)
      --no-kernel-check  skip the expected-kernel check (remote leg from slot mode)
      --timeout   boot timeout in seconds (default 900)
    exits: 0 ready line seen, 1 boot/kernel/operational failure, 2 usage
    EOF
    }

    die_usage() {
      log "$1"
      usage
      exit 2
    }

    release="" size="" label="" uki="" work=""
    device="" slot_image="" vault="" remote="" local=no timeout_sec=900 kernel_check=yes
    while [ $# -gt 0 ]; do
      case "$1" in
        --release) [ $# -ge 2 ] || die_usage "missing value for --release"; release="$2"; shift 2 ;;
        --size) [ $# -ge 2 ] || die_usage "missing value for --size"; size="$2"; shift 2 ;;
        --label) [ $# -ge 2 ] || die_usage "missing value for --label"; label="$2"; shift 2 ;;
        --uki) [ $# -ge 2 ] || die_usage "missing value for --uki"; uki="$2"; shift 2 ;;
        --work) [ $# -ge 2 ] || die_usage "missing value for --work"; work="$2"; shift 2 ;;
        --device) [ $# -ge 2 ] || die_usage "missing value for --device"; device="$2"; shift 2 ;;
        --slot-image) [ $# -ge 2 ] || die_usage "missing value for --slot-image"; slot_image="$2"; shift 2 ;;
        --vault) [ $# -ge 2 ] || die_usage "missing value for --vault"; vault="$2"; shift 2 ;;
        --remote) [ $# -ge 2 ] || die_usage "missing value for --remote"; remote="$2"; shift 2 ;;
        --timeout) [ $# -ge 2 ] || die_usage "missing value for --timeout"; timeout_sec="$2"; shift 2 ;;
        --local) local=yes; shift ;;
        --no-kernel-check) kernel_check=no; shift ;;
        --help|-h) usage; exit 2 ;;
        *) die_usage "unknown argument: $1" ;;
      esac
    done

    missing=""
    [ -n "$release" ] || missing="$missing --release"
    [ -n "$size" ] || missing="$missing --size"
    [ -n "$label" ] || missing="$missing --label"
    [ -n "$uki" ] || missing="$missing --uki"
    [ -n "$work" ] || missing="$missing --work"
    [ -z "$missing" ] || die_usage "missing required argument(s):$missing"
    case "$release" in
      *[!0-9a-f]*|"") die_usage "bad release digest: not hexadecimal: $release" ;;
    esac
    [ "''${#release}" -eq 64 ] || die_usage "bad release digest: not 64 hexadecimal characters"
    case "$size" in
      *[!0-9]*|"") die_usage "bad --size: not a positive integer: $size" ;;
    esac
    [ "$size" -gt 0 ] || die_usage "bad --size: not a positive integer: $size"
    case "$timeout_sec" in
      *[!0-9]*|"") die_usage "bad --timeout: not a positive integer: $timeout_sec" ;;
    esac
    [ "$timeout_sec" -gt 0 ] || die_usage "bad --timeout: not a positive integer: $timeout_sec"
    case "$label" in
      *[!A-Za-z0-9._-]*|"") die_usage "bad --label: not a plain partition label: $label" ;;
    esac
    [ "''${#label}" -le 36 ] || die_usage "bad --label: longer than a GPT label permits: $label"
    if [ -n "$device" ] && [ -n "$slot_image" ]; then
      die_usage "--device and --slot-image are mutually exclusive"
    fi
    if [ -z "$device" ] && [ -z "$slot_image" ]; then
      die_usage "one of --device or --slot-image is required"
    fi
    [ -f "$uki" ] || die_usage "UKI file not found: $uki"
    if [ -n "$device" ]; then
      [ -b "$device" ] || die_usage "slot device is not a block device: $device"
      device_bytes="$(blockdev --getsize64 "$device")"
      [ "$device_bytes" -ge "$size" ] || die_usage "slot device $device holds $device_bytes bytes, under --size $size"
    fi
    if [ -n "$slot_image" ]; then
      [ -f "$slot_image" ] || die_usage "slot image not found: $slot_image"
      # -L: callers pass mkRelease bundle symlinks (image/uki.efi); the
      # link target's size is the release size, not the symlink's.
      image_bytes="$(stat -Lc%s "$slot_image")"
      [ "$image_bytes" = "$size" ] || die_usage "slot image is $image_bytes bytes, --size says $size"
    fi
    if [ -n "$vault" ]; then
      [ -f "$vault" ] || die_usage "vault image not found: $vault"
    fi

    # --- remote leg ---------------------------------------------------------
    # The host is the consumer's argument; nothing about it is baked in.
    # Argument validation above runs first, so a malformed invocation
    # never reaches the network.
    if [ -n "$remote" ] && [ "$local" = no ]; then
      mkdir -p "$work/remote-stage" || { log "cannot create $work/remote-stage"; exit 1; }
      gate_root="$(cd -- "$(dirname -- "$0")/.." && pwd)"
      stage="$work/remote-stage"
      if [ -n "$device" ]; then
        head -c "$size" "$device" > "$stage/slot.img" \
          || { log "failed to copy the slot bytes out of $device"; exit 1; }
      else
        cp "$slot_image" "$stage/slot.img" \
          || { log "failed to stage the slot image"; exit 1; }
      fi
      [ "$(stat -Lc%s "$stage/slot.img")" = "$size" ] \
        || { log "staged slot image has the wrong size"; exit 1; }
      nix copy --to "ssh://$remote" "$gate_root" \
        || { log "failed to copy the gate closure to $remote"; exit 1; }
      remote_stage="$(ssh "$remote" 'mktemp -d /tmp/nixrescue-vm-gate.XXXXXX')" \
        || { log "cannot create a scratch directory on $remote"; exit 1; }
      # The scratch path was created by the remote mktemp above; it is
      # expanded on the client into the cleanup command on purpose.
      # shellcheck disable=SC2029
      remote_cleanup() { ssh "$remote" "rm -rf -- $remote_stage" >/dev/null 2>&1 || true; }
      # Inputs land in the remote scratch directory by scp; the UKI, the
      # slot image and the optional vault keep plain file names there.
      scp "$uki" "$remote:$remote_stage/uki.efi" \
        || { log "failed to copy the UKI to $remote"; remote_cleanup; exit 1; }
      scp "$stage/slot.img" "$remote:$remote_stage/slot.img" \
        || { log "failed to copy the slot image to $remote"; remote_cleanup; exit 1; }
      vault_args=()
      if [ -n "$vault" ]; then
        scp "$vault" "$remote:$remote_stage/vault.img" \
          || { log "failed to copy the vault image to $remote"; remote_cleanup; exit 1; }
        vault_args=(--vault "$remote_stage/vault.img")
      fi
      log "running the gate on $remote (slot image, UKI and closure staged there)"
      # The remote leg always arrives as --slot-image; without this the
      # originating slot-mode invocation would suddenly owe the image-mode
      # kernel check (kernel_check defaults to yes and is never cleared
      # for --device). Forward --no-kernel-check whenever the caller is
      # in slot mode or explicitly skipped the check.
      kernel_args=()
      if [ -n "$device" ] || [ "$kernel_check" = no ]; then
        kernel_args=(--no-kernel-check)
      fi
      rc=0
      ssh "$remote" "$gate_root/bin/nixrescue-vm-gate" --local \
        --release "$release" --size "$size" --label "$label" \
        --uki "$remote_stage/uki.efi" --slot-image "$remote_stage/slot.img" \
        "''${vault_args[@]}" "''${kernel_args[@]}" \
        --work "$remote_stage/work" --timeout "$timeout_sec" || rc=$?
      remote_cleanup
      # An ssh transport failure (255) is an operational failure, not a
      # gate verdict; 0/1/2 from the remote gate propagate unchanged.
      if [ "$rc" -gt 2 ]; then rc=1; fi
      exit "$rc"
    fi

    # --- local boot ---------------------------------------------------------
    mkdir -p "$work" || { log "cannot create work directory $work"; exit 1; }
    if [ -n "$device" ]; then
      slot_src="$work/slot.img"
      head -c "$size" "$device" > "$slot_src" \
        || { log "failed to copy the slot bytes out of $device"; exit 1; }
    else
      slot_src="$slot_image"
    fi
    [ "$(stat -Lc%s "$slot_src")" = "$size" ] \
      || { log "slot bytes have the wrong size"; exit 1; }
    if [ -n "$vault" ]; then
      cryptsetup isLuks "$vault" >/dev/null 2>&1 \
        || log "warning: the vault image is not a LUKS container; attaching it as-is"
    fi

    uki_bytes="$(stat -Lc%s "$uki")"
    mib=1048576
    esp_mib=$(( uki_bytes / mib + 16 ))
    [ "$esp_mib" -ge 32 ] || esp_mib=32
    slot_mib=$(( (size + mib - 1) / mib ))
    vault_mib=0
    if [ -n "$vault" ]; then
      vault_bytes="$(stat -Lc%s "$vault")"
      vault_mib=$(( (vault_bytes + mib - 1) / mib ))
    fi
    total_mib=$(( 2 + esp_mib + slot_mib + vault_mib ))

    esp_img="$work/esp.img"
    truncate -s ''${esp_mib}M "$esp_img"
    mkfs.vfat -F 32 -n NIXRESCUE "$esp_img" >/dev/null
    mmd -i "$esp_img" ::EFI ::EFI/BOOT
    mcopy -i "$esp_img" "$uki" ::EFI/BOOT/BOOTX64.EFI

    disk="$work/disk.img"
    truncate -s ''${total_mib}M "$disk"
    sgdisk -o "$disk" >/dev/null
    sgdisk -n "1:0:+''${esp_mib}MiB" -t 1:ef00 -c 1:ESP "$disk" >/dev/null
    sgdisk -n "2:0:+''${slot_mib}MiB" -t 2:8300 -c "2:$label" "$disk" >/dev/null
    if [ -n "$vault" ]; then
      sgdisk -n "3:0:+''${vault_mib}MiB" -t 3:8300 -c "3:$vault_label" "$disk" >/dev/null
    fi
    first_sector() {
      # sgdisk -i prints e.g. "First sector: 2048 (at 1024.0 KiB)"; dd
      # seek needs only the numeric sector field. Strip the label, then
      # let read split on whitespace (''${line#*:} leaves a leading
      # space, so a naive %% * would empty the field).
      local line _ label _rest sector
      line="$(sgdisk -i "$1" "$disk" | grep '^First sector:')"
      read -r _ label sector _rest <<< "$line"
      printf '%s' "$sector"
    }
    p1="$(first_sector 1)"
    p2="$(first_sector 2)"
    dd if="$esp_img" of="$disk" bs=512 seek="$p1" conv=notrunc status=none
    dd if="$slot_src" of="$disk" bs=512 seek="$p2" conv=notrunc status=none
    if [ -n "$vault" ]; then
      p3="$(first_sector 3)"
      dd if="$vault" of="$disk" bs=512 seek="$p3" conv=notrunc status=none
    fi

    vars_copy="$work/OVMF_VARS.fd"
    # install -m 0644, not cp: the store template is mode 0444 and the
    # pflash drive must be writable by this (non-root) caller.
    install -m 0644 "$ovmf_vars_template" "$vars_copy"

    log_file="$work/serial.log"
    : > "$log_file"
    kvm_args=""
    if [ -e /dev/kvm ] && [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
      kvm_args="-enable-kvm"
    else
      log "no usable /dev/kvm; booting under emulation (TCG), which is slow"
    fi

    ready_match() {
      # A serial prefix or a trailing CR must not hide the ready line:
      # match the marker anywhere on the line, not only at column 0.
      local line
      while IFS= read -r line || [ -n "$line" ]; do
        line="''${line%$'\r'}"
        case "$line" in
          *"$ready_line "*)
            case "$line" in
              *"release=$release"*"label=$label"*|*"label=$label"*"release=$release"*) return 0 ;;
            esac
            ;;
        esac
      done < "$log_file"
      return 1
    }

    qemu_pid=""
    cleanup_qemu() {
      if [ -n "$qemu_pid" ] && kill -0 "$qemu_pid" 2>/dev/null; then
        kill "$qemu_pid" 2>/dev/null || true
        wait "$qemu_pid" 2>/dev/null || true
      fi
    }
    trap cleanup_qemu EXIT

    log "booting release $release (label $label) under OVMF, timeout ''${timeout_sec}s"
    qemu-system-x86_64 $kvm_args \
      -m 2048 -smp 2 \
      -drive "file=$disk,format=raw,if=virtio" \
      -drive "if=pflash,format=raw,readonly=on,file=$ovmf_code" \
      -drive "if=pflash,format=raw,file=$vars_copy" \
      -boot order=c \
      -display none -monitor none -serial "file:$log_file" \
      -no-reboot -nic none &
    qemu_pid=$!

    deadline=$(( SECONDS + timeout_sec ))
    while :; do
      if ready_match; then
        kill "$qemu_pid" 2>/dev/null || true
        wait "$qemu_pid" 2>/dev/null || true
        qemu_pid=""
        break
      fi
      if ! kill -0 "$qemu_pid" 2>/dev/null; then
        break
      fi
      if [ "$SECONDS" -ge "$deadline" ]; then
        log "timeout after ''${timeout_sec}s without the ready line for release $release"
        kill "$qemu_pid" 2>/dev/null || true
        wait "$qemu_pid" 2>/dev/null || true
        qemu_pid=""
        tail -n 50 "$log_file" >&2 || true
        exit 1
      fi
      sleep 2
    done

    if ! ready_match; then
      log "no ready line for release $release (label $label) in the serial log"
      tail -n 50 "$log_file" >&2 || true
      exit 1
    fi
    if [ -n "$slot_image" ] && [ -n "$expected_kernel" ] && [ "$kernel_check" = yes ]; then
      grep -Fq -- "Linux version $expected_kernel" "$log_file" \
        || { log "kernel mismatch: the guest is not kernel $expected_kernel"; exit 1; }
    fi
    log "PASS: release $release booted from label $label"
  '';
}
