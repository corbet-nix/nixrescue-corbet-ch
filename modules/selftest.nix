# modules/selftest.nix
#
# C: the real-hardware self-test of the installed rescue release. Selected by the kernel option
# `nixrescue.selftest` (embedded in the signed self-test UKI), it runs WITHOUT any human input: no
# vault passphrase is asked for, no login is needed. It checks that the boot path this machine will
# need in an emergency actually worked -- slot resolution, the authenticated RAM copy, the storage
# and overlay drivers, the visible block devices, a working network, and sshd -- writes one JSON
# result per release to the ESP, and reboots. systemd-boot's LoaderEntryOneShot guarantees the next
# boot is the normal default again.
#
# FAIL-SAFE. Every way out of a self-test boot leaves a result and a reboot, with no
# human:
#   * The first thing the self-test writes is a FAILED result ("started, not finished"). A hang, a
#     crash or a power cut after that point therefore leaves a failed result, never "not tested".
#     The final write replaces it.
#   * The stage-2 deadline (`timeoutSec` after boot, started at sysinit, not after it) writes a
#     failed result with every check recorded so far, saves the boot log, and reboots.
#   * The stage-1 deadline resets the machine if the initrd still runs at `timeoutSec`.
#   * The reboot itself has a backstop: reboot(2) runs every driver's shutdown hook, and one that
#     never returns would hold the machine forever. A separate process forces SysRq b (an immediate
#     reset without driver shutdown) if the orderly restart has not happened `rebootBackstopSec`
#     later.
#   * The self-test UKI's command line carries `panic=10` and a hardware-watchdog timeout
#     (lib/selftest-kernel-params.nix), so a kernel panic or a lockup also ends in a reset.
#   * The boot's journal (kernel messages included) is written next to the JSON as
#     `<release>.log`, bounded, one per release: the next failure is diagnosable from the ESP.
#   * The main's arm tool (lib/mkReconciler.nix) records a failure when a consumed self-test boot
#     left no new result at all (a hang before stage 2).
#
# The result is evidence, not authority: the main system reads it on the next normal boot
# (lib.mkReconciler's `record` tool) and records pass/fail per slot. This module never decides
# which slot to boot and never writes a pointer or a boot entry.
{ config, options, lib, pkgs, ... }:

let
  cfg = config.nixrescue.selftest;

  # Every external command the script calls. writeShellApplication puts only its runtimeInputs in
  # front of the unit's default PATH (coreutils, findutils, grep, sed, systemd), and shellcheck does
  # not notice a command that is on neither. The `tools` check resolves each one at run time, so a
  # missing command is a failed check with its name in the JSON instead of a silently empty result.
  # An earlier version used `awk` to find the WiFi interface while it was on neither PATH, so it
  # reported "no WiFi interface is present" on a laptop whose radio worked. The script uses no awk.
  requiredCommands = [
    "date" "sed" "head" "tail" "tr" "cut" "cat" "dirname" "basename" "readlink" "uname" "stat"
    "sha256sum" "install" "rm" "mv" "mkdir" "shred" "sleep" "sync"
    "blkid" "lsblk" "mount" "umount" "dmesg" "rfkill" "setsid" "flock"
    "jq" "grep" "ip" "nmcli" "systemd-creds" "systemctl" "journalctl"
  ];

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
      # `run` (nixrescue-selftest.service) or `deadline` (the stage-2 hard bound).
      mode="''${1:-run}"
      state=/run/nixrescue-selftest
      checks="$state/checks.tsv"
      mkdir -p "$state"

      ms_now() { date +%s%3N; }
      add_check() { # <name> <ok|fail> <detail> <ms>
        local detail
        detail="$(printf '%s' "$3" | tr '\t\n' '  ')"
        printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$detail" "$4" >> "$checks"
        printf 'nixrescue-selftest: %-16s %s (%sms) %s\n' "$1" "$2" "$4" "$detail" >&2
      }

      # ── the release this boot authenticated ────────────────────────────────────────────────
      release_info="$(${cfg.releaseInfoCommand} 2>/dev/null || true)"
      release_digest="$(printf '%s\n' "$release_info" | sed -n 's/^image-sha256=//p')"
      case "$release_digest" in *[!0-9a-f]*|"") release_digest=unknown ;; esac
      [ "''${#release_digest}" -eq 64 ] || release_digest=unknown
      release_size="$(printf '%s\n' "$release_info" | sed -n 's/^image-size=//p')"
      case "$release_size" in *[!0-9]*|"") release_size=0 ;; esac
      init_path="$(printf '%s\n' "$release_info" | sed -n 's/^init=//p')"

      # ── the ESP that armed this boot ───────────────────────────────────────────────────────
      # Two passes: first an ESP that carries the transient self-test UKI this boot came from, then
      # any ESP with a rescue UKI or pointer. A rescue stick that happens to be plugged in must not
      # win over the ESP that armed this boot. Used for the sealed WiFi credential and the results.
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

      # The WiFi firmware the kernel actually loaded, as the driver reports it (iwlwifi: "loaded
      # firmware version 107.b2a0d4b2.0 bz-b0-fm-c0-c107.ucode op_mode iwlmld"); empty if none. With
      # the kernel release in the same JSON, a failure tells a kernel problem from a WiFi one.
      wifi_firmware_loaded() {
        dmesg 2>/dev/null | grep -o -E 'loaded firmware version [^ ]+ [^ ]+( op_mode [^ ]+)?' | tail -n1
      }

      # The started record, the final result and the deadline's result all go through here, under
      # one lock: whichever writes last leaves a complete JSON. `completed` is the extra check that
      # says whether the self-test reached its end; anything but ok makes the result a failure.
      write_result() ( # <completed: ok|fail> <completed detail>
        flock -w 30 8 || exit 1
        esp_device="$(find_esp)" || exit 1
        mnt="$state/esp-write"
        mkdir -p "$mnt"
        mount -o rw "$esp_device" "$mnt" 2>/dev/null || exit 1
        target_dir="$mnt${cfg.resultsDir}"
        rc=1
        if mkdir -p "$target_dir"; then
          started_ms="$(cat "$state/start-ms" 2>/dev/null || ms_now)"
          checks_json="$( { cat "$checks" 2>/dev/null
              printf 'completed\t%s\t%s\t%s\n' "$1" "$(printf '%s' "$2" | tr '\t\n' '  ')" "$(( $(ms_now) - started_ms ))"
            } | jq -Rn '[inputs | split("\t") | {key: .[0], value: {ok: (.[1] == "ok"), ms: (.[3] | tonumber), detail: .[2]}}] | from_entries')"
          passed=true
          [ "$1" = ok ] || passed=false
          if cut -f2 "$checks" 2>/dev/null | grep -qvx ok; then passed=false; fi
          jq -cn \
            --arg schema "nixrescue-selftest-v1" \
            --arg release "$release_digest" \
            --argjson release_size "$release_size" \
            --arg init "$init_path" \
            --arg started "$(cat "$state/started-utc" 2>/dev/null || echo unknown)" \
            --arg finished "$(date -u +%FT%TZ)" \
            --argjson duration_ms "$(( $(ms_now) - started_ms ))" \
            --argjson passed "$passed" \
            --arg slot_device "$(sed -n 's/^device=//p' "$state/slot" 2>/dev/null)" \
            --arg slot_label "$(sed -n 's/^label=//p' "$state/slot" 2>/dev/null)" \
            --arg slot_mode "$(sed -n 's/^mode=//p' "$state/slot" 2>/dev/null)" \
            --arg boot_id "$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)" \
            --arg kernel "$(uname -r)" \
            --arg wifi_firmware "$(wifi_firmware_loaded)" \
            --argjson checks "$checks_json" \
            '{schema: $schema, release: $release, release_size: $release_size, init: $init,
              started: $started, finished: $finished, duration_ms: $duration_ms, passed: $passed,
              slot: {device: $slot_device, label: $slot_label, mode: $slot_mode}, boot_id: $boot_id,
              kernel: $kernel, wifi_firmware: $wifi_firmware,
              checks: $checks}' > "$target_dir/.$release_digest.json.tmp" \
            && sync "$target_dir/.$release_digest.json.tmp" \
            && mv -f "$target_dir/.$release_digest.json.tmp" "$target_dir/$release_digest.json" \
            && sync \
            && rc=0
          printf '%s' "$esp_device" > "$state/esp-device"
        fi
        umount "$mnt" 2>/dev/null || true
        exit "$rc"
      ) 8>"$state/esp.lock"

      # The boot's own journal (kernel messages included), bounded, next to the JSON. One per
      # release: logs of other releases are removed, so the ESP holds at most one.
      write_evidence() ( # <reason>
        flock -w 30 8 || exit 1
        esp_device="$(find_esp)" || exit 1
        mnt="$state/esp-write"
        mkdir -p "$mnt"
        mount -o rw "$esp_device" "$mnt" 2>/dev/null || exit 1
        target_dir="$mnt${cfg.resultsDir}"
        rc=1
        if mkdir -p "$target_dir"; then
          for old in "$target_dir"/*.log; do
            [ -e "$old" ] && [ "$old" != "$target_dir/$release_digest.log" ] && rm -f "$old"
          done
          {
            printf 'nixrescue-selftest evidence: release=%s boot_id=%s reason=%s\n' \
              "$release_digest" "$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)" "$1"
            printf 'kernel: %s\ncmdline: %s\n' "$(uname -r)" "$(cat /proc/cmdline 2>/dev/null)"
            for w in /sys/class/watchdog/watchdog*; do
              [ -r "$w/identity" ] || continue
              printf 'watchdog: %s identity=%s state=%s timeout=%s\n' "''${w##*/}" \
                "$(cat "$w/identity" 2>/dev/null)" "$(cat "$w/state" 2>/dev/null)" "$(cat "$w/timeout" 2>/dev/null)"
            done
            printf -- '--- journal (this boot, last %s bytes)\n' ${toString cfg.evidenceLogBytes}
            journalctl -b -o short-monotonic --no-pager 2>&1 | tail -c ${toString cfg.evidenceLogBytes}
          } > "$target_dir/.$release_digest.log.tmp" \
            && sync "$target_dir/.$release_digest.log.tmp" \
            && mv -f "$target_dir/.$release_digest.log.tmp" "$target_dir/$release_digest.log" \
            && sync \
            && rc=0
        fi
        umount "$mnt" 2>/dev/null || true
        exit "$rc"
      ) 8>"$state/esp.lock"

      # Leave the self-test boot. reboot(2) runs every driver's shutdown hook first; one that never
      # returns would keep the machine on this screen until someone pulls the power. The backstop is
      # a separate process that forces SysRq b (a reset WITHOUT driver shutdown) if the orderly
      # restart has not happened ${toString cfg.rebootBackstopSec}s later. Everything that matters is
      # already synced and unmounted; the root is a RAM copy.
      leave() {
        sync
        setsid -f ${pkgs.runtimeShell} -c 'sleep ${toString cfg.rebootBackstopSec}; echo "nixrescue-selftest: the reboot did not happen within ${toString cfg.rebootBackstopSec}s; forcing a reset (SysRq b)" > /dev/console; echo b > /proc/sysrq-trigger' \
          < /dev/null > /dev/null 2>&1
        ${cfg.rebootCommand} || { echo "nixrescue-selftest: reboot command failed; forcing one" >&2; echo b > /proc/sysrq-trigger; }
      }

      # ── stage-2 hard deadline ──────────────────────────────────────────────────────────────
      if [ "$mode" = deadline ]; then
        reason="hard deadline ${toString cfg.timeoutSec}s after boot reached in stage 2"
        echo "nixrescue-selftest: $reason; recording a failed result and rebooting" > /dev/console
        if [ ! -e "$state/finished" ]; then
          if [ ! -e "$state/start-ms" ]; then
            # The self-test never started: count from boot.
            printf '%s\n' "$(( $(ms_now) - $(cut -d. -f1 /proc/uptime) * 1000 ))" > "$state/start-ms"
            echo unknown > "$state/started-utc"
          fi
          write_result fail "$reason before the self-test finished; the checks recorded so far are kept" \
            || echo "nixrescue-selftest: the deadline could not write a result to the ESP" > /dev/console
        fi
        write_evidence "$reason" || true
        leave
        exit 0
      fi

      : > "$checks"
      date -u +%FT%TZ > "$state/started-utc"
      ms_now > "$state/start-ms"

      # ── every command this script calls resolves ───────────────────────────────────────────
      t0="$(ms_now)"
      missing_commands=""
      for command_name in ${lib.escapeShellArgs requiredCommands}; do
        command -v "$command_name" > /dev/null 2>&1 || missing_commands="$missing_commands $command_name"
      done
      if [ -z "$missing_commands" ]; then
        add_check tools ok "${toString (builtins.length requiredCommands)} commands resolve" "$(( $(ms_now) - t0 ))"
      else
        add_check tools fail "not on PATH:$missing_commands" "$(( $(ms_now) - t0 ))"
      fi

      # ── slot resolution and the authenticated RAM copy ──────────────────────────────────────
      t0="$(ms_now)"
      if [ -r /run/nixrescue-active-slot-info ]; then
        slot_device="$(sed -n 's/^device=//p' /run/nixrescue-active-slot-info | head -n1)"
        slot_mode="$(sed -n 's/^mode=//p' /run/nixrescue-active-slot-info | head -n1)"
        slot_mounted="$(sed -n 's/^mounted=//p' /run/nixrescue-active-slot-info | head -n1)"
      else
        slot_device=""; slot_mode=""; slot_mounted=""
      fi
      slot_label="$(blkid -p -s PART_ENTRY_NAME -o value "$slot_device" 2>/dev/null | head -n1 | tr -d '\r\n')"
      [ -n "$slot_label" ] || slot_label="$(lsblk -dnro PARTLABEL "$slot_device" 2>/dev/null | head -n1 | tr -d '\r\n')"
      printf 'device=%s\nlabel=%s\nmode=%s\n' "$slot_device" "$slot_label" "$slot_mode" > "$state/slot"

      # The first result on the ESP says "started, not finished". From here on, no way out of this
      # boot -- a hang, a crash, a power cut -- can leave the release looking untested.
      write_result fail "started $(cat "$state/started-utc"); the self-test did not finish (a hang, a crash or a power loss after this point)" \
        || echo "nixrescue-selftest: could not write the started record to the ESP" >&2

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

      ${lib.optionalString cfg.wifi.enable ''
      # ── WiFi: the sealed credential, the radio, the connection ─────────────────────────────
      # The reconciler seals the configured SSID's PSK from sops against this self-test UKI's TPM PCR 11 and
      # writes the credential, the PCR policy public key and the signed PCR policy to the ESP. No
      # plaintext exists on any disk: the unsealed PSK lives in this tmpfs state directory only,
      # is handed to NetworkManager through a 0600 keyfile in /run, and is shredded below.
      #
      # A credential failure is reported with its real class in brackets, never as a blanket "stale":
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
      #
      # The radio is NOT looked up once at the start: a driver binds its firmware asynchronously,
      # so the netdev and NetworkManager's device appear seconds after udev settled (on a laptop
      # the netdev can show up seconds after the probe, NetworkManager's device later still). The
      # profile is installed as soon as the credential is unsealed, and the radio gets a bounded
      # wait of its own.
      t0="$(ms_now)"
      wifi_id=${lib.escapeShellArg cfg.wifi.credentialName}
      wifi_ssid=${lib.escapeShellArg cfg.wifi.ssid}
      wifi_dir=${lib.escapeShellArg cfg.wifi.credentialDir}
      wifi_ok=fail
      wifi_class=""
      wifi_detail=""
      wifi_checked=no
      wifi_radio=fail
      wifi_conn=skipped
      wifi_iface=""
      wifi_plain="$state/wifi/wifi.psk"
      wifi_err="$state/wifi/decrypt.err"
      wifi_keyfile="/run/NetworkManager/system-connections/$wifi_id.nmconnection"
      wifi_uki_sha=""
      wifi_configured=no
      mkdir -p "$state/wifi"

      # Wireless hardware the kernel can see on the PCI bus (class 0x0280), whether or not a driver
      # bound it: "pci <address> <vendor>:<device> sub <vendor>:<device> driver=<name|none>".
      wifi_pci() {
        local dev drv
        for dev in /sys/bus/pci/devices/*; do
          case "$(cat "$dev/class" 2>/dev/null)" in 0x0280*) ;; *) continue ;; esac
          drv="$(readlink "$dev/driver" 2>/dev/null)"
          printf 'pci %s %s:%s sub %s:%s driver=%s; ' "''${dev##*/}" \
            "$(cat "$dev/vendor" 2>/dev/null)" "$(cat "$dev/device" 2>/dev/null)" \
            "$(cat "$dev/subsystem_vendor" 2>/dev/null)" "$(cat "$dev/subsystem_device" 2>/dev/null)" \
            "''${drv##*/}"
        done
      }
      # The first wireless netdev the kernel created.
      wifi_netdev() {
        local d
        for d in /sys/class/net/*; do
          [ -e "$d/phy80211" ] || [ -d "$d/wireless" ] || continue
          printf '%s' "''${d##*/}"
          return 0
        done
        return 1
      }
      # "<device> <state>" of the first WiFi device NetworkManager may use (unmanaged ones are
      # someone else's, e.g. an access point).
      wifi_nm_device() {
        local dev type st
        while IFS=: read -r dev type st; do
          [ "$type" = wifi ] || continue
          [ "$st" = unmanaged ] && continue
          printf '%s %s\n' "$dev" "$st"
          return 0
        done < <(nmcli -t -f DEVICE,TYPE,STATE device 2>/dev/null)
        return 1
      }
      # Why no usable radio appeared, from the kernel's side: the hardware and its driver binding,
      # the wireless modules, rfkill, NetworkManager, and the last wireless kernel messages.
      wifi_diagnostics() {
        local mods="" m r rf="" kmsg
        for m in cfg80211 mac80211 iwlwifi iwlmld iwlmvm; do
          [ -d "/sys/module/$m" ] && mods="$mods $m"
        done
        for r in /sys/class/rfkill/rfkill*; do
          [ -r "$r/type" ] || continue
          rf="$rf $(cat "$r/type"):soft=$(cat "$r/soft" 2>/dev/null),hard=$(cat "$r/hard" 2>/dev/null)"
        done
        kmsg="$(dmesg 2>/dev/null | grep -i -E 'iwl|80211|regulatory|wlan|wlp|hwsim|Direct firmware load|firmware: failed' \
          | tail -n 8 | sed 's/^\[[^]]*\] *//' | tr '\n' '|' | cut -c1-900)"
        printf 'hardware: %s modules:%s; rfkill:%s; netdev: %s; NetworkManager: %s; kernel: %s' \
          "$(wifi_pci | sed 's/; $//')" "''${mods:- none}" "''${rf:- none}" "$(wifi_netdev || echo none)" \
          "$(systemctl is-active NetworkManager.service 2>&1 | head -n1) $(nmcli -t -f DEVICE,TYPE,STATE device 2>&1 | tr '\n' ' ' | cut -c1-200)" \
          "''${kmsg:-no wireless messages}"
      }

      if esp_device="$(find_esp)"; then
        wifi_mount="$state/wifi-esp"
        mkdir -p "$wifi_mount"
        if mount -o ro "$esp_device" "$wifi_mount" 2>/dev/null; then
          [ -d "$wifi_mount$wifi_dir" ] && wifi_configured=yes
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

      if [ "$wifi_configured" = no ]; then
        # The reconciler creates the credential directory only on hosts it seals for. A host
        # without it (a wired-only rescue) has no WiFi work to do, whatever radios it carries. The
        # checks are omitted rather than failed; the network check still runs over the wired NIC.
        # The shared release is therefore safe on every host.
        echo "nixrescue-selftest: wifi checks skipped (the ESP has no $wifi_dir: WiFi is not configured for this host)" >&2
      else
        wifi_checked=yes

        # 1. The credential.
        if [ ! -r "$state/wifi/$wifi_id.cred" ] \
          || [ ! -r "$state/wifi/$wifi_id.pcr-public-key.pem" ] \
          || [ ! -r "$state/wifi/$wifi_id.pcr-signature.json" ]; then
          wifi_class=absent
          wifi_detail="WiFi credential absent — re-seal pending [absent]: the ESP carries no complete sealed credential in $wifi_dir"
        elif SYSTEMD_LOG_LEVEL=debug systemd-creds decrypt --tpm2-device=auto --name="$wifi_id" \
            --tpm2-public-key="$state/wifi/$wifi_id.pcr-public-key.pem" \
            --tpm2-signature="$state/wifi/$wifi_id.pcr-signature.json" \
            "$state/wifi/$wifi_id.cred" "$wifi_plain" 2>"$wifi_err"; then
          wifi_ok=ok
          wifi_detail="unsealed ESP:$wifi_dir/$wifi_id.cred for SSID $wifi_ssid"
          # The profile goes in now, whether or not the radio is up yet. It is activated
          # explicitly below (autoconnect off) so every attempt and its error are on record.
          install -d -m 0700 /run/NetworkManager/system-connections
          rm -f "$wifi_keyfile"
          install -m 0600 /dev/null "$wifi_keyfile"
          {
            printf '[connection]\nid=%s\ntype=wifi\nautoconnect=false\n\n' "$wifi_id"
            printf '[wifi]\nmode=infrastructure\nssid=%s\n\n' "$wifi_ssid"
            printf '[wifi-security]\nkey-mgmt=wpa-psk\npsk=%s\n\n' "$(cat "$wifi_plain")"
            printf '[ipv4]\nmethod=auto\n\n[ipv6]\nmethod=auto\n'
          } > "$wifi_keyfile"
          nmcli connection reload > /dev/null 2>&1 || true
        else
          wifi_classify
        fi
        add_check wifi_credential "$wifi_ok" "$wifi_detail" "$(( $(ms_now) - t0 ))"

        # 2. The radio: the kernel's netdev and a NetworkManager device that is not "unavailable"
        # (an unavailable device has no supplicant yet or is rfkill-blocked).
        t0="$(ms_now)"
        rfkill_before="$(for r in /sys/class/rfkill/rfkill*; do [ "$(cat "$r/type" 2>/dev/null)" = wlan ] && printf '%s:soft=%s,hard=%s ' "''${r##*/}" "$(cat "$r/soft")" "$(cat "$r/hard")"; done)"
        rfkill unblock wifi > /dev/null 2>&1 || true
        nmcli radio wifi on > /dev/null 2>&1 || true
        wifi_state=""
        deadline=$(( $(date +%s) + ${toString cfg.wifi.interfaceWaitSec} ))
        while :; do
          if line="$(wifi_nm_device)"; then
            wifi_iface="''${line%% *}"
            wifi_state="''${line#* }"
            if [ "$wifi_state" != unavailable ]; then wifi_radio=ok; break; fi
          fi
          [ "$(date +%s)" -ge "$deadline" ] && break
          sleep 1
        done
        if [ "$wifi_radio" = ok ]; then
          wifi_driver="$(readlink "/sys/class/net/$wifi_iface/device/driver" 2>/dev/null)"
          add_check wifi_interface ok "$wifi_iface driver=''${wifi_driver##*/} firmware: $(wifi_firmware_loaded || true) NetworkManager state=$wifi_state; rfkill before: ''${rfkill_before:-none}" "$(( $(ms_now) - t0 ))"
        else
          add_check wifi_interface fail "no usable WiFi interface within ${toString cfg.wifi.interfaceWaitSec}s (NetworkManager device: ''${wifi_iface:-none} ''${wifi_state:-}; rfkill before: ''${rfkill_before:-none}); $(wifi_diagnostics)" "$(( $(ms_now) - t0 ))"
        fi

        # 3. The connection: retried until the budget is spent, because the first attempt can
        # precede the first scan that sees the SSID.
        if [ "$wifi_ok" = ok ] && [ "$wifi_radio" = ok ]; then
          t0="$(ms_now)"
          wifi_conn=fail
          attempts=0
          connect_deadline=$(( $(date +%s) + ${toString cfg.wifi.connectTimeoutSec} ))
          while :; do
            remaining=$(( connect_deadline - $(date +%s) ))
            [ "$remaining" -gt 0 ] || break
            [ "$remaining" -le 20 ] || remaining=20
            attempts=$((attempts + 1))
            nmcli device wifi rescan ifname "$wifi_iface" > /dev/null 2>&1 || true
            if nmcli --wait "$remaining" connection up "$wifi_id" ifname "$wifi_iface" \
              > /dev/null 2>"$state/wifi/nmcli.err"; then
              wifi_conn=ok
              break
            fi
            sleep 2
          done
          if [ "$wifi_conn" = ok ]; then
            add_check wifi_connect ok "NetworkManager connected $wifi_iface to $wifi_ssid (attempt $attempts)" "$(( $(ms_now) - t0 ))"
          else
            add_check wifi_connect fail "NetworkManager could not connect $wifi_iface to $wifi_ssid in ${toString cfg.wifi.connectTimeoutSec}s ($attempts attempts): $(tail -n1 "$state/wifi/nmcli.err" 2>/dev/null)" "$(( $(ms_now) - t0 ))"
          fi
        fi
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
      if [ "$wifi_checked" = yes ]; then
        if [ "$wifi_ok" != ok ]; then
          net_detail="$net_detail (WiFi credential not unsealed: ''${wifi_class:-unknown})"
        elif [ "$wifi_radio" != ok ]; then
          net_detail="$net_detail (WiFi: no usable interface)"
        elif [ "$wifi_conn" != ok ]; then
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
      nmcli connection delete "$wifi_id" > /dev/null 2>&1 || true
      rm -f "$wifi_keyfile"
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

      # ── the ESP accepts the result ─────────────────────────────────────────────────────────
      # Prove the result directory accepts a write BEFORE the JSON claims it did. The probe is
      # removed at once; a full ESP or a read-only remount fails here, not in the evidence.
      t0="$(ms_now)"
      esp_detail=""
      if esp_device="$(find_esp)"; then
        esp_mount="$state/esp"
        mkdir -p "$esp_mount"
        if mount -o rw "$esp_device" "$esp_mount" 2>/dev/null; then
          target_dir="$esp_mount${cfg.resultsDir}"
          if mkdir -p "$target_dir" 2>/dev/null \
            && printf 'nixrescue-selftest probe\n' > "$target_dir/.selftest-probe" 2>/dev/null \
            && sync "$target_dir/.selftest-probe" 2>/dev/null; then
            rm -f "$target_dir/.selftest-probe"
            esp_detail="$esp_device:${cfg.resultsDir}/$release_digest.json"
            add_check esp_write ok "$esp_detail" "$(( $(ms_now) - t0 ))"
          else
            add_check esp_write fail "the ESP accepted no write at ${cfg.resultsDir}" "$(( $(ms_now) - t0 ))"
          fi
          umount "$esp_mount" 2>/dev/null || true
        else
          add_check esp_write fail "could not mount $esp_device read-write" "$(( $(ms_now) - t0 ))"
        fi
      else
        add_check esp_write fail "no vfat ESP carrying the rescue entry was found" "$(( $(ms_now) - t0 ))"
      fi

      # From here the deadline must not replace the result: the final write is under way.
      touch "$state/finished"
      if write_result ok "every check ran to its end"; then
        overall=true
        cut -f2 "$checks" | grep -qvx ok && overall=false
      else
        overall=false
        esp_detail="none (the result could not be written)"
      fi

      summary="nixrescue-selftest: RESULT passed=$overall release=$release_digest json=''${esp_detail:-none}"
      printf '%s\n' "$summary" > /dev/console 2>/dev/null || true
      [ -c /dev/ttyS0 ] && printf '%s\n' "$summary" > /dev/ttyS0 2>/dev/null || true
      printf '%s\n' "$summary"

      write_evidence "finished passed=$overall" || echo "nixrescue-selftest: could not write the boot log to the ESP" >&2
      leave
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
      default = 240;
      description = ''
        The hard bound, counted from boot. A stage-1 watchdog resets the machine if the initrd still
        runs at this monotonic uptime, and a stage-2 timer (`OnBootSec`, started at sysinit) writes a
        failed result with the checks recorded so far and reboots. The normal self-test finishes far
        earlier and reboots itself; the bound covers the boot itself (about a minute on a laptop
        with a RAM copy) plus every check's own wait.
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
      description = ''
        Directory on the ESP that receives one `<release>.json` per self-test boot, plus the boot
        log of the most recent self-test as `<release>.log`.
      '';
    };

    evidenceLogBytes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 2097152;
      description = ''
        Upper bound for the boot log the self-test leaves on the ESP (the newest bytes are kept).
        Only one log exists at a time; logs of other releases are removed.
      '';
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
      description = "How the self-test leaves the machine. The SysRq backstop and the deadlines stand behind it.";
    };

    rebootBackstopSec = lib.mkOption {
      type = lib.types.ints.positive;
      default = 30;
      description = ''
        If the machine is still running this long after the self-test asked for the reboot, a
        detached process forces SysRq b: an immediate reset that skips the driver shutdown hooks
        an orderly reboot can hang in.
      '';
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
        description = ''
          The one WiFi network the self-test joins. Required when `wifi.enable` is true; there is
          no default, so a consumer who enables the WiFi self-test without naming a network fails
          at evaluation time instead of silently joining a built-in name. Set it in the consumer's
          own values, never in this repo.
        '';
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

      interfaceWaitSec = lib.mkOption {
        type = lib.types.ints.positive;
        default = 30;
        description = ''
          How long the radio may take to appear as a usable NetworkManager device. The driver loads
          its firmware asynchronously, so the interface exists only seconds after udev settled.
        '';
      };

      connectTimeoutSec = lib.mkOption {
        type = lib.types.ints.positive;
        default = 30;
        description = "The whole budget for NetworkManager to activate the WiFi profile (retried within it).";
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
        ExecStart = "${selftestScript}/bin/nixrescue-selftest run";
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
    # anywhere after switch-root still ends in a recorded failure and a reboot. Neither unit waits
    # for basic.target: the timer is started at sysinit, so a stage-2 boot that never gets further
    # is bounded too.
    systemd.services.nixrescue-selftest-deadline = {
      description = "nixrescue self-test: hard deadline in stage 2";
      unitConfig = {
        ConditionKernelCommandLine = cfg.kernelOption;
        DefaultDependencies = false;
      };
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${selftestScript}/bin/nixrescue-selftest deadline";
        StandardOutput = "journal+console";
        StandardError = "journal+console";
      };
    };

    systemd.timers.nixrescue-selftest-deadline = {
      unitConfig = {
        ConditionKernelCommandLine = cfg.kernelOption;
        DefaultDependencies = false;
      };
      wantedBy = [ "sysinit.target" ];
      timerConfig = {
        OnBootSec = cfg.timeoutSec;
        AccuracySec = "1s";
        Unit = "nixrescue-selftest-deadline.service";
      };
    };

    assertions = [
      {
        assertion = !cfg.wifi.enable || cfg.wifi.ssid != "";
        message = "nixrescue.selftest.wifi.ssid is required when wifi.enable = true; set it explicitly in the consumer's values (there is no default)";
      }
      {
        assertion = !cfg.wifi.enable
          || (lib.hasPrefix "/" cfg.wifi.credentialDir && !(lib.hasInfix ".." cfg.wifi.credentialDir));
        message = "nixrescue.selftest.wifi.credentialDir must be an absolute safe path within the ESP";
      }
      {
        assertion = lib.hasPrefix "/" cfg.resultsDir && !(lib.hasInfix ".." cfg.resultsDir);
        message = "nixrescue.selftest.resultsDir must be an absolute safe path within the ESP";
      }
    ];
  }

  (lib.mkIf cfg.wifi.enable {
    # The reconciler signs the credential's PCR 11 policy for the boot phase chain
    # enter-initrd:leave-initrd:sysinit:ready, exactly what systemd-measure predicts and what
    # systemd-stub plus the systemd-pcrphase barriers measure on a real machine. NixOS measures no
    # boot phase unless asked, so without these PCR 11 stays at the stub's section value, matches
    # no signed policy, and systemd-creds fails with ENOSTR ("Device not a stream").
    # nixrescue-selftest.service already orders itself after systemd-pcrphase.service, so it
    # decrypts under the `ready` value.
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
        # boot.initrd.systemd.enable was removed upstream (the systemd initrd is the only one):
        # it is read only while the option exists.
        assertion = config.systemd.tpm2.enable
          && (!(options.boot.initrd.systemd.enable.visible or true) || config.boot.initrd.systemd.enable)
          && config.boot.initrd.systemd.tpm2.enable;
        message = "nixrescue.selftest.wifi needs systemd TPM2 support in stage 1 and stage 2: the sealed credential's PCR 11 policy is measured by the systemd-pcrphase barriers";
      }
    ];
  })
  ]);
}
