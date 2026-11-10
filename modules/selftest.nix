# modules/selftest.nix
#
# C: the real-hardware self-test of the installed rescue release. Selected by the kernel option
# `nixrescue.selftest` (embedded in the signed self-test UKI), it runs WITHOUT any human input: no
# vault passphrase is asked for, no login is needed. It checks that the boot path this machine will
# need in an emergency actually worked -- slot resolution, the authenticated RAM copy, the storage
# and overlay drivers, the visible block devices, a working network, and sshd -- writes one JSON
# result per release to the ESP, and reboots. systemd-boot's LoaderEntryOneShot guarantees the next
# boot is the normal default again; the hard watchdog below guarantees the machine always continues
# even if a check hangs.
#
# The result is evidence, not authority: the main system reads it on the next normal boot
# (lib.mkReconciler's `record` tool) and records pass/fail per slot. This module never decides
# which slot to boot and never writes a pointer or a boot entry.
{ config, lib, pkgs, ... }:

let
  cfg = config.nixrescue.selftest;

  # GNU date's %3N gives millisecond timings; every check is timed around its own wait.
  selftestScript = pkgs.writeShellApplication {
    name = "nixrescue-selftest";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.util-linux
      pkgs.jq
      pkgs.gnugrep
      pkgs.gnused
      pkgs.iproute2
      pkgs.networkmanager
      pkgs.systemd
    ];
    text = ''
      set +e
      state=/run/nixrescue-selftest
      checks="$state/checks.tsv"
      mkdir -p "$state"
      : > "$checks"
      started_utc="$(date -u +%FT%TZ)"
      start_ms="$(date +%s%3N)"
      overall=ok

      ms_now() { date +%s%3N; }
      add_check() { # <name> <ok|fail> <detail> <ms>
        printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >> "$checks"
        [ "$2" = ok ] || overall=fail
        printf 'nixrescue-selftest: %-16s %s (%sms) %s\n' "$1" "$2" "$4" "$3" >&2
      }

      # ── slot resolution and the authenticated RAM copy ──────────────────────────────────────
      t0="$(ms_now)"
      if [ -r /run/nixrescue-active-slot-info ]; then
        slot_device="$(sed -n 's/^device=//p' /run/nixrescue-active-slot-info | head -n1)"
        slot_mode="$(sed -n 's/^mode=//p' /run/nixrescue-active-slot-info | head -n1)"
        slot_mounted="$(sed -n 's/^mounted=//p' /run/nixrescue-active-slot-info | head -n1)"
      else
        slot_device=""; slot_mode=""; slot_mounted=""
      fi
      if [ -n "$slot_device" ] && [ -n "$slot_mounted" ]; then
        add_check slot_resolution ok "device=$slot_device mounted=$slot_mounted" "$(( $(ms_now) - t0 ))"
      else
        add_check slot_resolution fail "no authenticated slot was recorded under /run" "$(( $(ms_now) - t0 ))"
      fi

      t0="$(ms_now)"
      ram_ok=fail
      ram_reason="mode=''${slot_mode:-unknown} mounted=''${slot_mounted:-unknown}"
      if [ "$slot_mode" = "RAM copy" ] && [ -s /run/nixrescue/image.squashfs ]; then
        case "$slot_mounted" in
          /dev/loop*) ram_ok=ok; ram_reason="mode=RAM copy mounted=$slot_mounted" ;;
        esac
      fi
      if [ "$ram_ok" = ok ]; then
        add_check ram_copy ok "$ram_reason" "$(( $(ms_now) - t0 ))"
      else
        add_check ram_copy fail "$ram_reason: the slot was not used through a RAM copy" "$(( $(ms_now) - t0 ))"
      fi
      slot_label="$(blkid -p -s PART_ENTRY_NAME -o value "$slot_device" 2>/dev/null | head -n1 | tr -d '\r\n')"
      [ -n "$slot_label" ] || slot_label="$(lsblk -dnro PARTLABEL "$slot_device" 2>/dev/null | head -n1 | tr -d '\r\n')"

      # ── drivers the rescue cannot work without ─────────────────────────────────────────────
      t0="$(ms_now)"
      missing=""
      for module in ${lib.concatMapStringsSep " " lib.escapeShellArg cfg.requireModules}; do
        [ -d "/sys/module/$module" ] || missing="$missing $module"
      done
      if [ -z "$missing" ]; then
        add_check drivers ok "loaded: ${lib.concatStringsSep " " cfg.requireModules}" "$(( $(ms_now) - t0 ))"
      else
        add_check drivers fail "missing modules:$missing" "$(( $(ms_now) - t0 ))"
      fi

      # ── block devices are visible ──────────────────────────────────────────────────────────
      t0="$(ms_now)"
      disks=0
      for uevent in /sys/class/block/*/uevent; do
        dir="$(dirname "$uevent")"
        size="$(cat "$dir/size" 2>/dev/null || echo 0)"
        [ "''${size:-0}" -gt 0 ] && disks=$((disks + 1))
      done
      if [ "$disks" -gt 0 ] && [ -b "$slot_device" ]; then
        add_check block_devices ok "$disks block devices with data; active slot is a block device" "$(( $(ms_now) - t0 ))"
      else
        add_check block_devices fail "block devices=$disks active_slot_block=$([ -b "$slot_device" ] && echo yes || echo no)" "$(( $(ms_now) - t0 ))"
      fi

      # ── the ESP that armed this boot ───────────────────────────────────────────────────────
      # Two passes: first an ESP that carries the transient self-test UKI this boot came from, then
      # any ESP with a rescue UKI or pointer. A rescue stick that happens to be plugged in must not
      # win over the ESP that armed this boot. Used for the sealed WiFi credential below and for
      # the self-test result at the end.
      find_esp() {
        local dev fstype m pass marker
        for pass in selftest rescue; do
          while IFS=' ' read -r dev fstype; do
            [ "$fstype" = vfat ] || continue
            m="$state/esp-probe"
            mkdir -p "$m"
            mount -o ro "$dev" "$m" 2>/dev/null || continue
            if [ "$pass" = selftest ]; then
              marker="$m/EFI/Linux/nixrescue-selftest.efi"
            else
              marker="$m/EFI/Linux/nixrescue.efi"
            fi
            if [ -e "$marker" ] || { [ "$pass" = rescue ] && [ -d "$m/EFI/nixrescue" ]; }; then
              umount "$m"
              printf '%s' "$dev"
              return 0
            fi
            umount "$m"
          done < <(lsblk -rno PATH,FSTYPE 2>/dev/null)
        done
        return 1
      }

      ${lib.optionalString cfg.wifi.enable ''
      # ── sealed WiFi credential ─────────────────────────────────────────────────────────────
      # The reconciler seals the CORBET PSK from sops against this self-test UKI's TPM PCR 11 and
      # writes the credential, the PCR policy public key and the signed PCR policy to the ESP. No
      # plaintext exists on any disk: the unsealed PSK lives in this tmpfs state directory only,
      # is handed to NetworkManager through a 0600 keyfile in /run, and is shredded below.
      #
      # A failure is reported with its real class in brackets, never as a blanket "stale":
      #   absent              the ESP carries no complete credential        (re-seal pending)
      #   stale               sealed for another self-test UKI              (re-seal pending)
      #   tpm-changed         sealed on another TPM, or before a TPM clear  (re-seal pending)
      #   credential-corrupt  the ciphertext does not parse                 (re-seal pending)
      #   signature-mismatch  PCR 11 is the sealed ready value, but the signed policy on the ESP
      #                       does not cover it                             (re-seal pending)
      #   pcr-policy-mismatch sealed for THIS UKI, but this boot's PCR 11 matches no signed phase:
      #                       a measurement fault in the rescue, which a re-seal does not fix
      #   pcr-state-mismatch  the TPM refused the PCR policy session
      #   tpm-lockout         the TPM is in dictionary-attack lockout
      #   no-tpm              the rescue sees no TPM2 resource manager device
      #   decrypt-error       anything else; systemd-creds' own last message is kept verbatim
      # PCR values are measurements, not secrets: the detail carries this boot's PCR 11 and the
      # sealed phase values so a mismatch is diagnosable from the JSON alone.
      t0="$(ms_now)"
      wifi_id=${lib.escapeShellArg cfg.wifi.credentialName}
      wifi_ssid=${lib.escapeShellArg cfg.wifi.ssid}
      wifi_dir=${lib.escapeShellArg cfg.wifi.credentialDir}
      wifi_ok=fail
      wifi_class=""
      wifi_detail=""
      wifi_checked=no
      wifi_plain="$state/wifi/wifi.psk"
      wifi_err="$state/wifi/decrypt.err"
      wifi_uki_sha=""
      wifi_iface="$(nmcli -t -f DEVICE,TYPE device 2>/dev/null | awk -F: '$2 == "wifi" { print $1; exit }')"
      mkdir -p "$state/wifi"
      if esp_device="$(find_esp)"; then
        wifi_mount="$state/wifi-esp"
        mkdir -p "$wifi_mount"
        if mount -o ro "$esp_device" "$wifi_mount" 2>/dev/null; then
          for f in "$wifi_id.cred" "$wifi_id.pcr-public-key.pem" "$wifi_id.pcr-signature.json" "$wifi_id.seal.json"; do
            if [ -r "$wifi_mount$wifi_dir/$f" ]; then
              cp "$wifi_mount$wifi_dir/$f" "$state/wifi/$f"
            fi
          done
          # The UKI this boot came from, to tell "sealed for another UKI" from "measured wrong".
          if [ -r "$state/wifi/$wifi_id.cred" ] && [ -r "$wifi_mount/EFI/Linux/nixrescue-selftest.efi" ]; then
            wifi_uki_sha="$(sha256sum "$wifi_mount/EFI/Linux/nixrescue-selftest.efi" 2>/dev/null | cut -d' ' -f1)"
          fi
          umount "$wifi_mount" 2>/dev/null || true
        fi
      fi
      wifi_pcr11="$(tr 'A-F' 'a-f' 2>/dev/null < /sys/class/tpm/tpm0/pcr-sha256/11 | tr -d '[:space:]')"
      [ -n "$wifi_pcr11" ] || wifi_pcr11=unreadable
      wifi_seal_field() { jq -r "$1 // empty" "$state/wifi/$wifi_id.seal.json" 2>/dev/null || true; }
      # Which sealed phase, if any, this boot's PCR 11 equals: "sysinit" means the ready phase was
      # never measured, "none" means no phase barrier ran at all or the UKI measured differently.
      wifi_pcr_phase() {
        local phase
        phase="$(jq -r --arg v "$wifi_pcr11" '.pcr11 // {} | to_entries[] | select(.value == $v) | .key' \
          "$state/wifi/$wifi_id.seal.json" 2>/dev/null | head -n1)"
        printf '%s' "''${phase:-none}"
      }
      # Classify by systemd's own messages, not by the final errno text: the errno of one and the
      # same failure changed between systemd point releases (a missing policy signature is ENXIO
      # "No such device or address" in 261.0 and ENOSTR "Device not a stream" in 261.2). The
      # decrypt therefore runs at debug level; its log holds digests and PCR values, never the
      # plaintext, and lives only in this tmpfs directory.
      wifi_log_has() { grep -q -F -e "$1" "$wifi_err" 2>/dev/null; }
      wifi_classify() {
        local err sealed_uki sealed_ready
        err="$(grep -v -E '^(WARNING|ERROR):esys' "$wifi_err" 2>/dev/null | tail -n1 || true)"
        sealed_uki="$(wifi_seal_field .selftest_uki_sha256)"
        sealed_ready="$(wifi_seal_field .pcr11.ready)"
        if [ ! -e /dev/tpmrm0 ]; then
          wifi_class=no-tpm
          wifi_detail="WiFi credential not unsealed [no-tpm]: the rescue sees no /dev/tpmrm0"
        elif wifi_log_has "Couldn't find signature for this PCR bank" || wifi_log_has "Signature lacks data for PCR bank"; then
          # The signed policy on the ESP has no entry for the PCR 11 this TPM holds.
          if [ -n "$sealed_uki" ] && [ -n "$wifi_uki_sha" ] && [ "$sealed_uki" != "$wifi_uki_sha" ]; then
            wifi_class=stale
            wifi_detail="WiFi credential stale — re-seal pending [stale]: sealed for self-test UKI ''${sealed_uki:0:12}, this boot's UKI is ''${wifi_uki_sha:0:12}"
          elif [ -n "$sealed_ready" ] && [ "$sealed_ready" = "$wifi_pcr11" ]; then
            wifi_class=signature-mismatch
            wifi_detail="WiFi credential stale — re-seal pending [signature-mismatch]: this boot's PCR 11 is the sealed ready value, but the signed policy on the ESP does not cover it (PCR11=$wifi_pcr11)"
          else
            wifi_class=pcr-policy-mismatch
            wifi_detail="WiFi credential not unsealed [pcr-policy-mismatch]: this boot's PCR 11 matches no signed phase although the seal is for this UKI (PCR11=$wifi_pcr11 equals sealed phase: $(wifi_pcr_phase); sealed ready=''${sealed_ready:-unknown}) — a measurement fault that a re-seal does not fix"
          fi
        elif wifi_log_has "does not belong to this TPM"; then
          wifi_class=tpm-changed
          wifi_detail="WiFi credential stale — re-seal pending [tpm-changed]: sealed on another TPM or before a TPM clear"
        elif wifi_log_has "TPM policy does not match current system state"; then
          wifi_class=pcr-state-mismatch
          wifi_detail="WiFi credential not unsealed [pcr-state-mismatch]: the TPM refused the PCR policy (PCR11=$wifi_pcr11)"
        elif wifi_log_has "lockout" || wifi_log_has "No locks available"; then
          wifi_class=tpm-lockout
          wifi_detail="WiFi credential not unsealed [tpm-lockout]: the TPM is in dictionary-attack lockout"
        elif wifi_log_has "Bad message" || wifi_log_has "corrupted" || wifi_log_has "too short" \
          || wifi_log_has "Unknown encryption format"; then
          wifi_class=credential-corrupt
          wifi_detail="WiFi credential stale — re-seal pending [credential-corrupt]: the sealed credential does not parse"
        else
          wifi_class=decrypt-error
          wifi_detail="WiFi credential not unsealed [decrypt-error]: systemd-creds failed (PCR11=$wifi_pcr11)"
        fi
        wifi_detail="$wifi_detail; systemd-creds: ''${err:-no message}"
      }
      if [ -z "$wifi_iface" ] && [ ! -r "$state/wifi/$wifi_id.cred" ]; then
        # A machine with no WiFi hardware and no sealed credential (srv's wired rescue) has no
        # WiFi work to do. The check is omitted rather than failed; the network check still runs
        # over the wired NIC. The shared release is therefore safe on every host.
        wifi_detail="no WiFi interface and no sealed credential"
      elif [ ! -r "$state/wifi/$wifi_id.cred" ] \
        || [ ! -r "$state/wifi/$wifi_id.pcr-public-key.pem" ] \
        || [ ! -r "$state/wifi/$wifi_id.pcr-signature.json" ]; then
        wifi_checked=yes
        wifi_class=absent
        wifi_detail="WiFi credential absent — re-seal pending [absent]: the ESP carries no complete sealed credential in $wifi_dir"
      elif SYSTEMD_LOG_LEVEL=debug systemd-creds decrypt --tpm2-device=auto --name="$wifi_id" \
          --tpm2-public-key="$state/wifi/$wifi_id.pcr-public-key.pem" \
          --tpm2-signature="$state/wifi/$wifi_id.pcr-signature.json" \
          "$state/wifi/$wifi_id.cred" "$wifi_plain" 2>"$wifi_err"; then
        wifi_checked=yes
        wifi_ok=ok
        wifi_detail="unsealed ESP:$wifi_dir/$wifi_id.cred for SSID $wifi_ssid"
        if [ -n "$wifi_iface" ]; then
          wifi_keyfile="/run/NetworkManager/system-connections/$wifi_id.nmconnection"
          install -d -m 0700 /run/NetworkManager/system-connections
          rm -f "$wifi_keyfile"
          install -m 0600 /dev/null "$wifi_keyfile"
          {
            printf '[connection]\nid=%s\ntype=wifi\nautoconnect=true\nautoconnect-priority=100\n\n' "$wifi_id"
            printf '[wifi]\nmode=infrastructure\nssid=%s\n\n' "$wifi_ssid"
            printf '[wifi-security]\nkey-mgmt=wpa-psk\npsk=%s\n\n' "$(cat "$wifi_plain")"
            printf '[ipv4]\nmethod=auto\n\n[ipv6]\nmethod=auto\n'
          } > "$wifi_keyfile"
          if nmcli connection reload >/dev/null 2>&1 \
            && nmcli --wait ${toString cfg.wifi.connectTimeoutSec} connection up "$wifi_id" \
              >/dev/null 2>"$state/wifi/nmcli.err"; then
            wifi_detail="$wifi_detail; NetworkManager connected $wifi_iface"
          else
            wifi_ok=fail
            wifi_detail="WiFi credential unsealed but NetworkManager could not connect on $wifi_iface ($(tail -n1 "$state/wifi/nmcli.err" 2>/dev/null || true))"
          fi
        else
          wifi_detail="$wifi_detail; no WiFi interface is present"
        fi
      else
        wifi_checked=yes
        wifi_classify
      fi
      if [ "$wifi_checked" = yes ]; then
        add_check wifi_credential "$wifi_ok" "$wifi_detail" "$(( $(ms_now) - t0 ))"
      else
        echo "nixrescue-selftest: wifi_credential skipped ($wifi_detail)" >&2
      fi
      ''}

      # ── network up ─────────────────────────────────────────────────────────────────────────
      # The fleet rescue gets its address over DHCP through NetworkManager. The check is the
      # resulting fact (a global IPv4 address on a non-loopback interface), not the protocol:
      # a static address is just as usable in an emergency.
      t0="$(ms_now)"
      net_ok=fail
      net_detail="no global IPv4 address appeared"
      ${lib.optionalString cfg.wifi.enable ''
      if [ "$wifi_checked" = yes ] && [ "$wifi_ok" != ok ]; then
        if [ -n "$wifi_class" ]; then
          net_detail="$net_detail (WiFi credential not unsealed: $wifi_class)"
        else
          net_detail="$net_detail (WiFi unsealed but not connected)"
        fi
      fi
      ''}
      deadline=$(( $(date +%s) + ${toString cfg.networkWaitSec} ))
      while :; do
        line="$(ip -o -4 addr show scope global 2>/dev/null | head -n1)"
        if [ -n "$line" ]; then
          net_ok=ok
          net_detail="$line"
          break
        fi
        [ "$(date +%s)" -ge "$deadline" ] && break
        sleep 1
      done
      add_check network "$net_ok" "$net_detail" "$(( $(ms_now) - t0 ))"

      ${lib.optionalString cfg.wifi.enable ''
      # The credential has served its one purpose: drop the NetworkManager profile and the
      # decrypted PSK now. The ESP keeps only the TPM-sealed ciphertext.
      nmcli connection delete "$wifi_id" >/dev/null 2>&1 || true
      rm -f "/run/NetworkManager/system-connections/$wifi_id.nmconnection"
      shred -u "$wifi_plain" 2>/dev/null || rm -f "$wifi_plain"
      rm -f "$state/wifi/decrypt.err" "$state/wifi/nmcli.err" \
        "$state/wifi/$wifi_id.cred" "$state/wifi/$wifi_id.pcr-public-key.pem" \
        "$state/wifi/$wifi_id.pcr-signature.json" "$state/wifi/$wifi_id.seal.json"
      ''}

      # ── sshd up ────────────────────────────────────────────────────────────────────────────
      t0="$(ms_now)"
      ssh_ok=fail
      deadline=$(( $(date +%s) + ${toString cfg.sshdWaitSec} ))
      while :; do
        if systemctl is-active --quiet sshd.service; then ssh_ok=ok; break; fi
        [ "$(date +%s)" -ge "$deadline" ] && break
        sleep 1
      done
      add_check sshd "$ssh_ok" "$(systemctl is-active sshd.service 2>&1 | head -n1)" "$(( $(ms_now) - t0 ))"

      # ── write the JSON result to the ESP ──────────────────────────────────────────────────
      release_digest="$(${cfg.releaseInfoCommand} 2>/dev/null | sed -n 's/^image-sha256=//p' || true)"
      case "$release_digest" in *[!0-9a-f]*|"") release_digest=unknown ;; esac
      [ "''${#release_digest}" -eq 64 ] || release_digest=unknown
      release_size="$(${cfg.releaseInfoCommand} 2>/dev/null | sed -n 's/^image-size=//p' || true)"
      [ -n "$release_size" ] || release_size=0
      init_path="$(${cfg.releaseInfoCommand} 2>/dev/null | sed -n 's/^init=//p' || true)"

      t0="$(ms_now)"
      esp_detail=""
      esp_ok=fail
      if esp_device="$(find_esp)"; then
        esp_mount="$state/esp"
        mkdir -p "$esp_mount"
        if mount -o rw "$esp_device" "$esp_mount" 2>/dev/null; then
          target_dir="$esp_mount${cfg.resultsDir}"
          # Prove the result directory accepts a write BEFORE the JSON claims it did. The probe is
          # removed at once; a full ESP or a read-only remount fails here, not in the evidence.
          if mkdir -p "$target_dir" 2>/dev/null \
            && printf 'nixrescue-selftest probe\n' > "$target_dir/.selftest-probe" 2>/dev/null \
            && sync "$target_dir/.selftest-probe" 2>/dev/null; then
            rm -f "$target_dir/.selftest-probe"
            esp_ok=ok
            esp_detail="$esp_device:${cfg.resultsDir}/$release_digest.json"
          else
            esp_detail="the ESP accepted no write at ${cfg.resultsDir}"
          fi
          add_check esp_write "$esp_ok" "$esp_detail" "$(( $(ms_now) - t0 ))"

          if [ "$esp_ok" = ok ]; then
            checks_json="$(jq -Rn '[inputs | split("\t") | {key: .[0], value: {ok: (.[1] == "ok"), ms: (.[3] | tonumber), detail: .[2]}}] | from_entries' < "$checks")"
            finished_utc="$(date -u +%FT%TZ)"
            duration_ms="$(( $(ms_now) - start_ms ))"
            if [ "$overall" = ok ]; then passed=true; else passed=false; fi
            jq -cn \
              --arg schema "nixrescue-selftest-v1" \
              --arg release "$release_digest" \
              --argjson release_size "$release_size" \
              --arg init "$init_path" \
              --arg started "$started_utc" \
              --arg finished "$finished_utc" \
              --argjson duration_ms "$duration_ms" \
              --argjson passed "$passed" \
              --arg slot_device "$slot_device" \
              --arg slot_label "$slot_label" \
              --arg slot_mode "$slot_mode" \
              --arg boot_id "$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)" \
              --argjson checks "$checks_json" \
              '{schema: $schema, release: $release, release_size: $release_size, init: $init,
                started: $started, finished: $finished, duration_ms: $duration_ms, passed: $passed,
                slot: {device: $slot_device, label: $slot_label, mode: $slot_mode}, boot_id: $boot_id,
                checks: $checks}' > "$target_dir/.$release_digest.json.tmp"
            sync "$target_dir/.$release_digest.json.tmp" 2>/dev/null || true
            mv -f "$target_dir/.$release_digest.json.tmp" "$target_dir/$release_digest.json" || true
            sync
          fi
          umount "$esp_mount" 2>/dev/null || true
        else
          esp_detail="could not mount $esp_device read-write"
          add_check esp_write "$esp_ok" "$esp_detail" "$(( $(ms_now) - t0 ))"
        fi
      else
        esp_detail="no vfat ESP carrying the rescue entry was found"
        add_check esp_write "$esp_ok" "$esp_detail" "$(( $(ms_now) - t0 ))"
      fi

      summary="nixrescue-selftest: RESULT passed=$([ "$overall" = ok ] && echo true || echo false) release=$release_digest json=''${esp_detail:-none}"
      printf '%s\n' "$summary" > /dev/console 2>/dev/null || true
      [ -c /dev/ttyS0 ] && printf '%s\n' "$summary" > /dev/ttyS0 2>/dev/null || true
      printf '%s\n' "$summary"

      sync
      ${cfg.rebootCommand} || { echo "nixrescue-selftest: reboot command failed; forcing one" >&2; echo b > /proc/sysrq-trigger; }
    '';
  };
in
{
  options.nixrescue.selftest = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Compose the self-test capability. It is dormant on every normal boot and only runs when the
        kernel command line carries `kernelOption` (embedded in the signed self-test UKI). Importing
        this module is the opt-in; no other switch exists.
      '';
    };

    kernelOption = lib.mkOption {
      type = lib.types.str;
      default = "nixrescue.selftest";
      description = "The kernel command-line option that selects the self-test.";
    };

    timeoutSec = lib.mkOption {
      type = lib.types.ints.positive;
      default = 180;
      description = ''
        The hard bound. A stage-1 watchdog reboots if the initrd still runs at this monotonic
        uptime, and a stage-2 timer (`OnBootSec`) reboots if the system is still up this long after
        boot. The normal self-test finishes far earlier and reboots itself.
      '';
    };

    requireModules = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "squashfs" "overlay" "loop" "vfat" ];
      description = "Kernel modules that must be present (as /sys/module entries) for the boot path.";
    };

    networkWaitSec = lib.mkOption {
      type = lib.types.ints.positive;
      default = 30;
      description = "How long to wait for a global IPv4 address before the network check fails.";
    };

    sshdWaitSec = lib.mkOption {
      type = lib.types.ints.positive;
      default = 30;
      description = "How long to wait for sshd before the check fails.";
    };

    resultsDir = lib.mkOption {
      type = lib.types.str;
      default = "/EFI/nixrescue/selftest";
      description = "Directory on the ESP that receives one `<release>.json` per self-test boot.";
    };

    releaseInfoCommand = lib.mkOption {
      type = lib.types.str;
      default = "/run/current-system/sw/bin/nixrescue-release-info";
      description = ''
        Absolute command that reports the release identity authenticated by the booted UKI. The
        module ships it through modules/nixrescue.nix; an absolute path because both the service
        unit and the writeShellApplication wrapper replace PATH.
      '';
    };

    rebootCommand = lib.mkOption {
      type = lib.types.str;
      default = "systemctl reboot -ff --no-block";
      description = "How the self-test leaves the machine. The watchdog is the backstop.";
    };

    wifi = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Bring WiFi up in the self-test from a credential the reconciler sealed from sops against
          this self-test UKI's TPM PCR 11. Off by default: a machine with a wired NIC does not need
          it, and the attended rescue gets its profiles from the vault instead. The credential,
          its PCR policy public key and its signed PCR policy live on the ESP; no plaintext is
          written anywhere persistent.
        '';
      };

      ssid = lib.mkOption {
        type = lib.types.str;
        default = "CORBET";
        description = "The one WiFi network the self-test joins.";
      };

      credentialName = lib.mkOption {
        type = lib.types.strMatching "[A-Za-z0-9_.-]+";
        default = "nixrescue-wifi";
        description = ''
          Base name of the sealed credential and of the NetworkManager profile. The reconciler's
          seal tool writes `<name>.cred`, `<name>.pcr-public-key.pem` and
          `<name>.pcr-signature.json` under `credentialDir`.
        '';
      };

      credentialDir = lib.mkOption {
        type = lib.types.str;
        default = "/EFI/nixrescue/wifi";
        description = "Directory on the ESP that carries the sealed credential and its PCR policy.";
      };

      connectTimeoutSec = lib.mkOption {
        type = lib.types.ints.positive;
        default = 30;
        description = "How long NetworkManager may take to activate the WiFi profile before the check fails.";
      };
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [ {
    # The initrd watchdog cannot use `sysctl`; make Magic SysRq available from the kernel command
    # line so its last resort is not itself a hang. A rescue trusts physical access by design.
    boot.kernelParams = [ "sysrq_always_enabled=1" ];

    systemd.services.nixrescue-selftest = {
      description = "nixrescue: automatic self-test of the installed rescue release (C)";
      unitConfig = {
        ConditionKernelCommandLine = cfg.kernelOption;
        DefaultDependencies = false;
      };
      wantedBy = [ "multi-user.target" ];
      after = [ "systemd-udev-settle.service" "NetworkManager.service" "systemd-pcrphase.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        TimeoutStartSec = cfg.timeoutSec + 60;
        ExecStart = "${selftestScript}/bin/nixrescue-selftest";
        StandardOutput = "journal+console";
        StandardError = "journal+console";
      };
    };

    # Stage-1 half of the hard bound: it starts early, counts from boot, and cannot outlive
    # switch-root (initrd units are stopped there), so it only catches a stage-1 hang.
    boot.initrd.systemd.services.nixrescue-selftest-deadline = {
      description = "nixrescue self-test: hard deadline in the initrd";
      unitConfig = {
        ConditionKernelCommandLine = cfg.kernelOption;
        DefaultDependencies = false;
      };
      wantedBy = [ "initrd.target" ];
      after = [ "systemd-modules-load.service" ];
      serviceConfig = {
        Type = "simple";
        ExecStart = "${pkgs.writeShellScript "nixrescue-selftest-deadline-initrd" ''
          set +e
          deadline=${toString cfg.timeoutSec}
          now=$(cut -d. -f1 /proc/uptime)
          [ "''${now:-0}" -lt "$deadline" ] && sleep $((deadline - now))
          echo "nixrescue-selftest: hard deadline ${toString cfg.timeoutSec}s reached in the initrd; rebooting" > /dev/console
          sync
          echo b > /proc/sysrq-trigger
        ''}";
      };
    };

    # Stage-2 half: fires `timeoutSec` after BOOT (CLOCK_MONOTONIC includes stage 1), so a hang
    # anywhere after switch-root still ends in a reboot.
    systemd.services.nixrescue-selftest-deadline = {
      description = "nixrescue self-test: hard deadline in stage 2";
      unitConfig.ConditionKernelCommandLine = cfg.kernelOption;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${pkgs.writeShellScript "nixrescue-selftest-deadline" ''
          set +e
          echo "nixrescue-selftest: hard deadline ${toString cfg.timeoutSec}s reached in stage 2; rebooting" > /dev/console
          sync
          ${cfg.rebootCommand} || echo b > /proc/sysrq-trigger
        ''}";
      };
    };

    systemd.timers.nixrescue-selftest-deadline = {
      unitConfig.ConditionKernelCommandLine = cfg.kernelOption;
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = cfg.timeoutSec;
        AccuracySec = "1s";
        Unit = "nixrescue-selftest-deadline.service";
      };
    };

    assertions = [
      {
        assertion = !cfg.wifi.enable
          || (lib.hasPrefix "/" cfg.wifi.credentialDir && !(lib.hasInfix ".." cfg.wifi.credentialDir));
        message = "nixrescue.selftest.wifi.credentialDir must be an absolute safe path within the ESP";
      }
    ];
  }

  (lib.mkIf cfg.wifi.enable {
    # The reconciler signs the credential's PCR 11 policy for the boot phase chain
    # enter-initrd:leave-initrd:sysinit:ready, exactly what systemd-measure predicts and what
    # systemd-stub plus the systemd-pcrphase barriers measure on a real machine. NixOS measures no
    # boot phase unless asked, so without these PCR 11 stays at the stub's section value, matches
    # no signed policy, and systemd-creds fails with ENOSTR ("Device not a stream"; the
    # Elitebook's C of 9621616c, 2026-11-10). nixrescue-selftest.service already orders itself
    # after systemd-pcrphase.service, so it decrypts under the `ready` value.
    systemd.tpm2.pcrphases.enable = true;
    boot.initrd.systemd.tpm2.pcrphases.enable = true;

    # Upstream force-reboots when a phase cannot be extended. A rescue must come up on a broken
    # TPM too; a missed extension only leaves PCR 11 outside the one signed chain, so the
    # credential stays sealed and nothing else depends on these barriers.
    systemd.services.systemd-pcrphase.unitConfig.FailureAction = "none";
    systemd.services.systemd-pcrphase-sysinit.unitConfig.FailureAction = "none";
    boot.initrd.systemd.services.systemd-pcrphase-initrd.unitConfig.FailureAction = "none";

    assertions = [
      {
        assertion = config.systemd.tpm2.enable && config.boot.initrd.systemd.enable
          && config.boot.initrd.systemd.tpm2.enable;
        message = "nixrescue.selftest.wifi needs systemd TPM2 support in stage 1 and stage 2: the sealed credential's PCR 11 policy is measured by the systemd-pcrphase barriers";
      }
    ];
  })
  ]);
}
