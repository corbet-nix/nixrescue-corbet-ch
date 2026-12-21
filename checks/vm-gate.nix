# checks/vm-gate.nix
#
# Build check for lib/vmGate.nix (`nixrescue-vm-gate`, the machine
# QEMU/KVM boot gate): the tool builds (writeShellApplication therefore
# also shellchecks it), argument validation exits 2 with usage, a bad
# release digest exits 2, a missing --device/--slot-image exits 2, and
# the built script carries no remote hostname or address literal (the
# `--remote` host is always the consumer's argument). The full QEMU
# boot proof stays in reconciler-vm-test; this check does not boot QEMU
# -- `--remote` is exercised only as a pure argument (reaching the
# network would be the wrong proof here, and the remote leg's own
# argument validation must refuse a malformed invocation before any
# ssh is attempted).
{ pkgs, lib, mkVmGate }:

let
  goodDigest = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
  gate = mkVmGate { inherit pkgs; };
  gateKernel = mkVmGate { inherit pkgs; expectedKernel = "6.99.0"; };
  # A 1 MiB slot image whose size matches the --size below, so argument
  # validation passes cleanly to the --device/--slot-image requirement
  # and to the remote-argument case.
  slotImage = pkgs.runCommand "nixrescue-vm-gate-slot-fixture" { } ''
    head -c 1048576 /dev/zero > "$out"
  '';
  # A bundle-style symlink to the slot image: the gate must follow it
  # (stat -L) when validating --size, as mkRelease callers pass symlinks.
  slotImageLink = pkgs.runCommand "nixrescue-vm-gate-slot-link-fixture" { } ''
    ln -s ${slotImage} "$out"
  '';
  # Assembled from pieces on separate lines so this check's own source
  # never carries the literals it forbids in the built gate script
  # (rule 5: a forbidden-looking string is never one literal on a source
  # line; the full pattern exists only at run time).
  personalUser =
    "rich"
    + "c";
  fleetMarker =
    "FLEET-RESCUE"
    + "-READY";
  repoPattern = lib.concatStringsSep "|" [
    personalUser
    "corbet\\.ch"
    "[0-9]{1,3}\\.[0-9]{1,3}\\.[0-9]{1,3}\\.[0-9]{1,3}"
    fleetMarker
    "192\\.168\\."
    "10\\.[0-9]+\\.[0-9]+\\.[0-9]+"
    "172\\.(1[6-9]|2[0-9]|3[01])\\.[0-9]+\\.[0-9]+"
  ];
in
pkgs.runCommand "nixrescue-vm-gate-check"
{
  nativeBuildInputs = [ pkgs.coreutils pkgs.gnugrep pkgs.gptfdisk ];
  passedCount = "24";
  inherit slotImage slotImageLink;
}
  ''
    set -u

    bin="${gate}/bin/nixrescue-vm-gate"
    test -x "$bin" || { echo "FAIL: ${gate} has no executable nixrescue-vm-gate" >&2; exit 1; }
    script="$(cat "$bin")"

    fails=0
    expect2() {
      desc="$1"; shift
      if "$@" >gate.out 2>gate.err; then
        echo "  FAIL: $desc did not exit 2" >&2
        fails=$((fails + 1))
      else
        rc=$?
        if [ "$rc" -eq 2 ] && grep -q "usage:" gate.err; then
          echo "  ok: $desc"
        else
          echo "  FAIL: $desc exited $rc (want 2 with usage)" >&2
          fails=$((fails + 1))
        fi
      fi
    }
    expect_not2() {
      desc="$1"; shift
      if "$@" >gate.out 2>gate.err; then rc=0; else rc=$?; fi
      if [ "$rc" -ne 2 ]; then
        echo "  ok: $desc (exit $rc)"
      else
        echo "  FAIL: $desc exited 2" >&2
        cat gate.err >&2 || true
        fails=$((fails + 1))
      fi
    }

    # --- usage ------------------------------------------------------------
    expect2 "no arguments" "$bin"
    expect2 "--help exits 2 with usage" "$bin" --help

    # --- digest validation --------------------------------------------------
    expect2 "non-hex digest exits 2" "$bin" \
      --release zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz \
      --size 1048576 --label nixrescue-a --uki "$slotImage" \
      --work "$PWD/work-bad-hex" --device /dev/null
    expect2 "short digest exits 2" "$bin" \
      --release abc123 --size 1048576 --label nixrescue-a --uki "$slotImage" \
      --work "$PWD/work-short" --slot-image "$slotImage"

    # --- slot source requirement --------------------------------------------
    expect2 "no --device/--slot-image exits 2" "$bin" \
      --release ${goodDigest} --size 1048576 --label nixrescue-a \
      --uki "$slotImage" --work "$PWD/work-noslot"
    expect2 "both --device and --slot-image exits 2" "$bin" \
      --release ${goodDigest} --size 1048576 --label nixrescue-a \
      --uki "$slotImage" --work "$PWD/work-both" \
      --device /dev/null --slot-image "$slotImage"

    # --- size / timeout validation ------------------------------------------
    expect2 "zero --size exits 2" "$bin" \
      --release ${goodDigest} --size 0 --label nixrescue-a \
      --uki "$slotImage" --work "$PWD/work-zerosize" --slot-image "$slotImage"
    expect2 "non-numeric --timeout exits 2" "$bin" \
      --release ${goodDigest} --size 1048576 --label nixrescue-a \
      --uki "$slotImage" --work "$PWD/work-badtimeout" \
      --slot-image "$slotImage" --timeout soon

    # --- bundle symlink sizes (stat -L) -----------------------------------------
    # mkRelease callers pass symlinks (image/uki.efi); the gate must measure
    # the target, so a symlinked slot image of the right size validates and
    # one of the wrong size is refused, never by its link length.
    # --timeout 15: validation passes (exit is not 2), then the boot of
    # the zero-filled fixture times out quickly instead of running the
    # gate's 900 s default under emulation.
    expect_not2 "symlinked --slot-image of the right size passes validation" "$bin" \
      --release ${goodDigest} --size 1048576 --label nixrescue-a \
      --uki "$slotImageLink" --work "$PWD/work-link-ok" --slot-image "$slotImageLink" \
      --timeout 15
    expect2 "symlinked --slot-image of the wrong size exits 2" "$bin" \
      --release ${goodDigest} --size 2097152 --label nixrescue-a \
      --uki "$slotImage" --work "$PWD/work-link-bad" --slot-image "$slotImageLink"

    # --- --remote is a pure argument -----------------------------------------
    # A malformed invocation must be refused by argument validation
    # before any network use: with a bad digest the gate exits 2 even
    # when --remote names an unroutable placeholder host.
    expect2 "--remote with a bad digest exits 2 before any ssh" "$bin" \
      --remote unreachable.invalid \
      --release abc --size 1048576 --label nixrescue-a \
      --uki "$slotImage" --work "$PWD/work-remote-bad" --slot-image "$slotImage"

    # --- branding / baked values --------------------------------------------
    if printf '%s' "$script" | grep -q "nixrescue-vm-gate"; then
      echo "  ok: binary carries the nixrescue-vm-gate name"
    else
      echo "  FAIL: binary does not carry the nixrescue-vm-gate name" >&2
      fails=$((fails + 1))
    fi
    if printf '%s' "$script" | grep -q "NIXRESCUE-READY"; then
      echo "  ok: generic ready-line default is baked in"
    else
      echo "  FAIL: generic ready-line default missing" >&2
      fails=$((fails + 1))
    fi
    if printf '%s' "$script" | grep -Eq "${repoPattern}"; then
      echo "  FAIL: built script carries a remote hostname/address or fleet literal" >&2
      printf '%s' "$script" | grep -En "${repoPattern}" >&2 || true
      fails=$((fails + 1))
    else
      echo "  ok: no remote hostname/address or fleet literal in the script"
    fi
    if printf '%s' "$script" | grep -q "qemu-system-x86_64"; then
      echo "  ok: local leg boots QEMU"
    else
      echo "  FAIL: no QEMU invocation" >&2
      fails=$((fails + 1))
    fi
    if printf '%s' "$script" | grep -q "enable-kvm"; then
      echo "  ok: KVM is used when available"
    else
      echo "  FAIL: no KVM flag" >&2
      fails=$((fails + 1))
    fi
    if printf '%s' "$script" | grep -q -- "--slot-image"; then
      echo "  ok: image mode is present"
    else
      echo "  FAIL: image mode missing" >&2
      fails=$((fails + 1))
    fi
    if printf '%s' "$script" | grep -q "stat -Lc%s"; then
      echo "  ok: sizes follow symlinks (stat -L)"
    else
      echo "  FAIL: no stat -L in the script" >&2
      fails=$((fails + 1))
    fi
    if printf '%s' "$script" | grep -q -- "-boot order=c"; then
      echo "  ok: boot order targets the hard disk"
    else
      echo "  FAIL: boot order does not target the hard disk" >&2
      fails=$((fails + 1))
    fi
    if printf '%s' "$script" | grep -q "install -m 0644"; then
      echo "  ok: OVMF vars copy is made writable"
    else
      echo "  FAIL: OVMF vars copy is not made writable" >&2
      fails=$((fails + 1))
    fi
    if printf '%s' "$script" | grep -q -- "--no-kernel-check"; then
      echo "  ok: remote slot-to-image kernel check can be carried across"
    else
      echo "  FAIL: no way to skip the kernel check on the remote leg" >&2
      fails=$((fails + 1))
    fi
    if printf '%s\n' "$script" | grep -Eq '\[ -n "\$device" \] \|\| \[ "\$kernel_check" = no \]'; then
      echo "  ok: remote leg forwards --no-kernel-check from slot mode"
    else
      echo "  FAIL: remote leg does not forward --no-kernel-check from slot mode" >&2
      fails=$((fails + 1))
    fi

    # --- expectedKernel baking ------------------------------------------------
    if "${gateKernel}/bin/nixrescue-vm-gate" --help 2>kernel.err; then rc=0; else rc=$?; fi
    [ "$rc" -eq 2 ] || { echo "  FAIL: kernel-gate --help exited $rc (want 2)" >&2; fails=$((fails + 1)); }
    if grep -q "6.99.0" "${gateKernel}/bin/nixrescue-vm-gate"; then
      echo "  ok: expectedKernel is baked into the kernel-gate build"
    else
      echo "  FAIL: expectedKernel not baked in" >&2
      fails=$((fails + 1))
    fi
    if printf '%s' "$script" | grep -q "6.99.0"; then
      echo "  FAIL: the default gate carries another gate's kernel" >&2
      fails=$((fails + 1))
    else
      echo "  ok: the default gate carries no kernel expectation"
    fi

    # --- the gate tool is directly consumable as vmTest.command --------------
    # The reconciler's VM tool invokes the command with the pending
    # file's arguments; that invocation shape must at least parse and
    # reach validation (a bad digest exits 2).
    expect2 "reconciler-style invocation with a bad digest exits 2" "$bin" \
      --release deadbeef --size 1048576 --device /dev/null \
      --label nixrescue-a --uki "$slotImage" --work "$PWD/work-reconciler" \
      --timeout 900

    # --- first_sector parses real sgdisk output (direct, not masked) -----
    # Extract first_sector from the built gate and run it against a real
    # GPT image made here. A failure exits 1 by itself, never via the
    # expect_not2 wrapper that masked the dd failure before.
    sed -n '/^first_sector() {$/,/^}$/p' "$bin" > first_sector.sh
    head -c 67108864 /dev/zero > sector.img
    sgdisk -o sector.img >/dev/null
    sgdisk -n 1:0:+32MiB -t 1:ef00 -c 1:ESP sector.img >/dev/null
    disk=sector.img
    export disk
    # shellcheck disable=SC1091
    . ./first_sector.sh
    p1="$(first_sector 1)"
    if [ "$p1" = "2048" ]; then
      echo "  ok: first_sector parses sgdisk output to 2048"
    else
      echo "  FAIL: first_sector returned [$p1], want 2048" >&2
      fails=$((fails + 1))
    fi
    if dd if=/dev/zero of=sector.img bs=512 seek="$p1" count=1 conv=notrunc status=none 2>/dev/null; then
      echo "  ok: dd seek with the parsed sector succeeds"
    else
      echo "  FAIL: dd seek=\"$p1\" failed" >&2
      fails=$((fails + 1))
    fi

    if [ "$fails" -ne 0 ]; then
      echo "nixrescue vm-gate check FAILED ($fails failures)" >&2
      exit 1
    fi
    echo "all $passedCount nixrescue vm-gate tests passed"
    touch "$out"
  ''
