# Reconcile one immutable nixrescue release onto either a raw A/B/C set or one explicit in-place
# slot, plus the matching bounded UKI history.
#
# This is intentionally a plain function: NixOS and system-manager hosts both produce ordinary
# systemd units, while nixdeploy invokes the same resulting command after a successful receiver
# pass. The command accepts the signed manifest's artifact path as its only optional argument and
# refuses if it differs from the release compiled into the running system closure.
#
# TESTED-SLOT ROTATION (rescue slots are always tested): with `selfTest` set,
# an atomic A/B/C medium no longer publishes a release the moment its bytes are written. A new
# release goes to an inactive slot; the installed (and therefore bootable) UKI plus the ESP pointer
# keep naming the previously tested release. Only after the QEMU boot test (B) passed for the new
# slot is the new UKI installed and the pointer moved. The real-hardware self-test (C) runs later,
# riding on a reboot that happens anyway, and its pass/fail is recorded per slot. The last slot
# whose release passed B or C is never overwritten while it is the only one.
#
# The same function also exposes the surrounding tools as `passthru.selfTest`:
#   record    read self-test JSON results from the ESP into the per-slot state
#   arm       arm the next boot as a one-shot into the self-test UKI (only when no C pass exists);
#             a consumed one-shot that left no new result is recorded as a failed C
#   maintain  record, reconcile, arm: the command a nixdeploy receiver points at
#   vm        run the configured QEMU boot test (B) for a pending slot write
{ pkgs
, name
, release
, slots
, updateMode ? "atomic-slots"
, espMountPoint ? "/boot"
, espFileName ? "nixrescue.efi"
, pointerFile ? "/EFI/nixrescue/current"
, historyKeep ? 3
, signing ? { enable = false; dbKey = null; dbCert = null; }
, selfTest ? null
  # The per-host state directory. Only tests override it; hosts keep the default.
, stateDir ? null
}:

let
  inherit (pkgs) lib;
  historyFileName = index:
    if index == 0 then espFileName
    else if index == 1 then "${lib.removeSuffix ".efi" espFileName}-prev.efi"
    else "${lib.removeSuffix ".efi" espFileName}-prev-${toString index}.efi";
  historyFiles = map historyFileName (lib.range 0 (historyKeep - 1));
  signEnabled = signing.enable or false;
  dbKey = signing.dbKey or null;
  dbCert = signing.dbCert or null;
  slotCount = builtins.length slots;

  selfTestEnabled = selfTest != null;
  stEntryId = if selfTestEnabled then (selfTest.entryId or "nixrescue-selftest.efi") else "nixrescue-selftest.efi";
  stResultsDir = if selfTestEnabled then (selfTest.resultsDir or "/EFI/nixrescue/selftest") else "/EFI/nixrescue/selftest";
  stTimeoutSec = if selfTestEnabled then (selfTest.timeoutSec or 180) else 180;
  stVm = if selfTestEnabled then (selfTest.vmTest or null) else null;
  stWifi = if selfTestEnabled then (selfTest.wifi or null) else null;
  stWifiEnabled = stWifi != null;
  stWifiSopsFile = if stWifiEnabled then (stWifi.sopsFile or null) else null;
  stWifiPcrKeyFile = if stWifiEnabled then (stWifi.pcrKeyFile or null) else null;
  stWifiPcrPublicKey = if stWifiEnabled then (stWifi.pcrPublicKey or null) else null;
  stWifiSopsAgeKeyFile = if stWifiEnabled then (stWifi.sopsAgeKeyFile or "") else "";
  stWifiSsid = if stWifiEnabled then (stWifi.ssid or "") else "";
  stWifiCredentialName = if stWifiEnabled then (stWifi.credentialName or "nixrescue-wifi") else "nixrescue-wifi";
  stWifiCredentialDir = if stWifiEnabled then (stWifi.credentialDir or "/EFI/nixrescue/wifi") else "/EFI/nixrescue/wifi";
  # Only an atomic medium has an INACTIVE slot a boot test can gate publication on. An in-place
  # medium still runs B after the write and records the result, but nothing in front of it exists to
  # gate: the one slot can only hold one release.
  stVmGate = stVm != null && updateMode == "atomic-slots";
  stVmCommand = if stVm != null then stVm.command else null;
  stVmPath = if stVm != null then (stVm.path or [ ]) else [ ];
  stVmTimeoutSec = if stVm != null then (stVm.timeoutSec or 900) else 900;

  # The slot-choice policy lives in its own file so the generated actuator and the table-driven
  # check run the exact same code (checks/slot-choice-test.sh).
  slotChoiceLib = builtins.readFile ./slot-choice.sh;

  escape = lib.escapeShellArg;
  slotDevicesBash = lib.concatMapStringsSep " " escape slots;

  stateDirLiteral = if stateDir != null then stateDir else "/var/lib/nixrescue/${name}";
in
assert lib.assertMsg (builtins.elem updateMode [ "atomic-slots" "in-place" ])
  "nixrescue.mkReconciler: updateMode must be either atomic-slots or in-place";
assert lib.assertMsg
  (if updateMode == "atomic-slots" then slotCount >= 3 else slotCount == 1)
  "nixrescue.mkReconciler: atomic-slots requires at least three slots; in-place requires exactly one";
assert historyKeep > 0;
assert lib.assertMsg (lib.hasPrefix "/" pointerFile && !(lib.hasInfix ".." pointerFile))
  "nixrescue.mkReconciler: pointerFile must be an absolute safe path within the ESP";
assert lib.assertMsg
  (if updateMode == "atomic-slots" then historyKeep >= 2 else historyKeep == 1)
  "nixrescue.mkReconciler: atomic-slots requires current plus previous UKIs; in-place permits current only";
assert (!signEnabled) || (dbKey != null && dbCert != null);
assert lib.assertMsg (!selfTestEnabled || (builtins.match "[A-Za-z0-9._-]+\\.efi" stEntryId) != null)
  "nixrescue.mkReconciler: selfTest.entryId must be a plain .efi file name";
assert lib.assertMsg (!stWifiEnabled || (stWifi ? ssid) && stWifiSsid != "")
  "nixrescue.mkReconciler: selfTest.wifi.ssid is required and must not be empty";
assert lib.assertMsg (!stWifiEnabled || (stWifiSopsFile != null && stWifiPcrKeyFile != null && stWifiPcrPublicKey != null))
  "nixrescue.mkReconciler: selfTest.wifi requires sopsFile, pcrKeyFile and pcrPublicKey";
assert lib.assertMsg (!stWifiEnabled || (builtins.match "[A-Za-z0-9_.-]+" stWifiCredentialName) != null)
  "nixrescue.mkReconciler: selfTest.wifi.credentialName must be a plain file name";
assert lib.assertMsg (!stWifiEnabled || (lib.hasPrefix "/" stWifiCredentialDir && !(lib.hasInfix ".." stWifiCredentialDir)))
  "nixrescue.mkReconciler: selfTest.wifi.credentialDir must be an absolute safe path within the ESP";
# selfTest.vmTest is allowed in BOTH modes: on atomic slots it gates publication, on the single
# in-place slot it is recorded evidence for the only release that medium can hold.

let
  reconciler = pkgs.writeShellApplication {
    name = "nixrescue-reconcile-${name}";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.diffutils
      pkgs.util-linux
      pkgs.binutils
      pkgs.gnugrep
      pkgs.gnused
      pkgs.squashfsTools
    ] ++ lib.optionals signEnabled [ pkgs.sbsigntool ];
    text = ''
      set -euo pipefail

      ${slotChoiceLib}

      declared_release=${escape (toString release)}
      requested_release="''${1:-$declared_release}"
      if [ "$requested_release" != "$declared_release" ]; then
        echo "nixrescue-reconcile-${name}: signed manifest named $requested_release, but this system declares $declared_release" >&2
        exit 1
      fi

      image="$declared_release/image"
      unsigned_uki="$declared_release/uki.efi"
      ${lib.optionalString selfTestEnabled ''
      unsigned_selftest_uki="$declared_release/uki-selftest.efi"
      ''}
      image_sha256_file="$declared_release/image-sha256"
      image_size_file="$declared_release/image-size"
      slot_devices=(${slotDevicesBash})
      history_files=(${lib.concatMapStringsSep " " escape historyFiles})
      expected_init="$(tr -d '\r\n' < "$declared_release/init-path")"
      case "$expected_init" in
        /nix/store/*/init) ;;
        *) echo "nixrescue-reconcile-${name}: invalid release init path: $expected_init" >&2; exit 1 ;;
      esac

      esp=${escape espMountPoint}
      esp_dir="$esp/EFI/Linux"
      [ -d "$esp" ] || { echo "nixrescue-reconcile-${name}: ESP mount is absent: $esp" >&2; exit 1; }
      [ "$(findmnt -nro FSTYPE --target "$esp")" = vfat ] || {
        echo "nixrescue-reconcile-${name}: $esp is not a mounted vfat ESP" >&2
        exit 1
      }
      [ -r "$image" ] && [ -r "$unsigned_uki" ] \
        && [ -r "$image_sha256_file" ] && [ -r "$image_size_file" ] || {
        echo "nixrescue-reconcile-${name}: release bundle is incomplete: $declared_release" >&2
        exit 1
      }
      ${lib.optionalString selfTestEnabled ''
      [ -r "$unsigned_selftest_uki" ] || {
        echo "nixrescue-reconcile-${name}: release has no self-test UKI: $unsigned_selftest_uki" >&2
        exit 1
      }
      ''}
      expected_image_sha256="$(tr -d '\r\n' < "$image_sha256_file")"
      expected_image_size="$(tr -d '\r\n' < "$image_size_file")"
      case "$expected_image_sha256" in
        *[!0-9a-f]*|"")
          echo "nixrescue-reconcile-${name}: release has an invalid image SHA-256 digest" >&2
          exit 1
          ;;
      esac
      [ "''${#expected_image_sha256}" -eq 64 ] || {
        echo "nixrescue-reconcile-${name}: release image digest is not 64 hexadecimal characters" >&2
        exit 1
      }
      case "$expected_image_size" in
        *[!0-9]*|""|0)
          echo "nixrescue-reconcile-${name}: release has an invalid image size" >&2
          exit 1
          ;;
      esac
      [ "$(stat -Lc%s "$image")" = "$expected_image_size" ] || {
        echo "nixrescue-reconcile-${name}: image byte length disagrees with release metadata" >&2
        exit 1
      }

      # Cheap coherence: a receiver may run this every minute. When the declared release is exactly
      # the one recorded as coherent, compare only what the last successful pass wrote: the ESP file's
      # size and SHA-256, the pointer, and the slot's size and first 4 MiB (the squashfs header and its
      # first blocks). That reads about 50 MB instead of the 0.9 GB image plus a full hash of every slot,
      # and finishes well under a second. Anything that differs, a missing record, or a requested full
      # verification (NIXRESCUE_FULL_VERIFY=1 or --full-verify) takes the complete path below, which
      # remains the only path that writes.
      state_dir=${escape stateDirLiteral}
      state_file="$state_dir/coherent"
      slots_file="$state_dir/slots"
      pending_file="$state_dir/pending-b"
      staged_dir="$state_dir/staged"
      slot_head_bytes=4194304
      full_verify=no
      [ "''${NIXRESCUE_FULL_VERIFY:-}" != 1 ] || full_verify=yes

      mkdir -p "$state_dir" "$staged_dir"

      # One writer at a time: the VM test records its result into the same state.
      exec 9>"$state_dir/lock"
      flock -w 300 9

      state_get() {
        sed -n "s/^$1=//p" "$state_file" | head -n1
      }

      cheap_coherent() {
        local current_file slot label
        [ -r "$state_file" ] || return 1
        [ "$(state_get release)" = "$declared_release" ] || return 1
        [ "$(state_get image_sha256)" = "$expected_image_sha256" ] || return 1
        [ "$(state_get image_size)" = "$expected_image_size" ] || return 1
        current_file="$esp_dir/${builtins.elemAt historyFiles 0}"
        [ -f "$current_file" ] || return 1
        [ "$(stat -c%s "$current_file")" = "$(state_get esp_size)" ] || return 1
        [ "$(sha256sum "$current_file" | cut -d' ' -f1)" = "$(state_get esp_sha256)" ] || return 1
        slot="$(state_get slot)"
        [ -n "$slot" ] && [ -b "$slot" ] || return 1
        case " ''${slot_devices[*]} " in *" $slot "*) ;; *) return 1 ;; esac
        findmnt -rn --source "$(readlink -f "$slot")" >/dev/null && return 1
        [ "$expected_image_size" -le "$(blockdev --getsize64 "$slot")" ] || return 1
        [ "$(head -c "$slot_head_bytes" "$slot" | sha256sum | cut -d' ' -f1)" = "$(state_get slot_head_sha256)" ] || return 1
        label="$(state_get label)"
        [ -n "$label" ] && [ "$(tr -d '\r\n' < "$esp${pointerFile}" 2>/dev/null)" = "$label" ] || return 1
      }

      if [ "$full_verify" = no ] && cheap_coherent; then
        echo "nixrescue-reconcile-${name}: release unchanged and recorded coherent (cheap check): $declared_release"
        exit 0
      fi

      # A failed VM boot test is not retried by an autonomous loop: the working rescue stays, and
      # the next release (or an operator removing this marker) is the way forward. Without this,
      # every receiver tick would re-read and re-hash whole slots to rediscover the same failure.
      ${lib.optionalString stVmGate ''
      if [ -r "$state_dir/failed-$expected_image_sha256" ]; then
        echo "nixrescue-reconcile-${name}: the VM boot test (B) failed for $declared_release; the installed rescue is unchanged (remove $state_dir/failed-$expected_image_sha256 to retry)"
        exit 0
      fi
      ''}

      [ "$(sha256sum "$image" | cut -d' ' -f1)" = "$expected_image_sha256" ] || {
        echo "nixrescue-reconcile-${name}: image digest disagrees with release metadata" >&2
        exit 1
      }

      work="$(mktemp -d -t nixrescue-reconcile-${name}-XXXXXX)"
      probe="$work/probe"
      mkdir -p "$probe"
      cleanup() {
        mountpoint -q "$probe" && umount "$probe" || true
        find "$work" -type f -exec shred -u {} \; 2>/dev/null || true
        rm -rf "$work"
      }
      trap cleanup EXIT

      uki_cmdline() {
        local file="$1" section="$work/cmdline-$RANDOM" rewritten="$work/objcopy-$RANDOM"
        [ -r "$file" ] || return 1
        [ "$(head -c2 "$file")" = MZ ] || return 1
        # With no explicit output, objcopy rewrites its input in place even for --dump-section.
        # Never mutate an ESP UKI after signature verification; discard the rewritten copy.
        objcopy --dump-section ".cmdline=$section" "$file" "$rewritten" >/dev/null 2>&1 || return 1
        rm -f "$rewritten"
        tr -d '\000' < "$section"
        rm -f "$section"
      }

      uki_parameter() {
        local file="$1" key="$2" command_line argument found=""
        command_line="$(uki_cmdline "$file")" || return 1
        for argument in $command_line; do
          if [ "''${argument%%=*}" = "$key" ]; then
            found="''${argument#*=}"
          fi
        done
        [ -n "$found" ] || return 1
        printf '%s\n' "$found"
      }

      uki_has_token() {
        local command_line
        command_line="$(uki_cmdline "$1")" || return 1
        case " $command_line " in *" $2 "*) return 0 ;; esac
        return 1
      }

      uki_init() {
        local found
        found="$(uki_parameter "$1" init)" || return 1
        case "$found" in /nix/store/*/init) printf '%s\n' "$found" ;; *) return 1 ;; esac
      }

      uki_image_sha256() {
        local found
        found="$(uki_parameter "$1" nixrescue.imageSha256)" || return 1
        case "$found" in *[!0-9a-f]*|"") return 1 ;; esac
        [ "''${#found}" -eq 64 ] || return 1
        printf '%s\n' "$found"
      }

      uki_image_size() {
        local found
        found="$(uki_parameter "$1" nixrescue.imageSize)" || return 1
        case "$found" in *[!0-9]*|""|0) return 1 ;; esac
        printf '%s\n' "$found"
      }

      signature_valid() {
        ${if signEnabled then ''
        sbverify --cert ${escape dbCert} "$1" >/dev/null 2>&1
        '' else ''
        [ "$(head -c2 "$1")" = MZ ]
        ''}
      }

      declare -A slot_hash_cache=()
      slot_hash() {
        local slot="$1" size="$2" key="$1|$2"
        if [ -n "''${slot_hash_cache[$key]+present}" ]; then
          SLOT_HASH_RESULT="''${slot_hash_cache[$key]}"
          return 0
        fi
        [ -b "$slot" ] || return 1
        [ "$size" -le "$(blockdev --getsize64 "$slot")" ] || return 1
        SLOT_HASH_RESULT="$(head -c "$size" "$slot" | sha256sum | cut -d' ' -f1)" || return 1
        slot_hash_cache["$key"]="$SLOT_HASH_RESULT"
      }

      slot_matches_image() {
        local slot="$1" hash="$2" size="$3"
        slot_hash "$slot" "$size" || return 1
        [ "$SLOT_HASH_RESULT" = "$hash" ]
      }

      slot_has_release() {
        local slot="$1" init="$2" relative listing
        local hash="$3" size="$4"
        slot_matches_image "$slot" "$hash" "$size" || return 1
        [ -b "$slot" ] || return 1
        relative="''${init#/nix/store/}"
        # Read the squashfs metadata instead of mounting it: the main in front of a rescue is
        # not guaranteed to have the squashfs filesystem module loaded/available (a laptop
        # failed `mount -t squashfs` with "unknown filesystem type"), and the
        # verifier only needs to list two paths. unsquashfs reads the slot read-only.
        listing="$(unsquashfs -l "$slot" 2>/dev/null)" || return 1
        case "$listing" in
          *"squashfs-root/$relative"*) ;;
          *) return 1 ;;
        esac
        case "$listing" in
          *"squashfs-root/nix-path-registration"*) return 0 ;;
        esac
        return 1
      }

      any_slot_has_release() {
        local init="$1" hash="$2" size="$3" slot
        for slot in "''${slot_devices[@]}"; do
          slot_has_release "$slot" "$init" "$hash" "$size" && return 0
        done
        return 1
      }

      valid_entry() {
        local file="$1" init hash size
        signature_valid "$file" || return 1
        init="$(uki_init "$file")" || return 1
        hash="$(uki_image_sha256 "$file")" || return 1
        size="$(uki_image_size "$file")" || return 1
        any_slot_has_release "$init" "$hash" "$size"
      }

      uki_matches_declared_release() {
        local file="$1"
        signature_valid "$file" \
          && [ "$(uki_init "$file")" = "$expected_init" ] \
          && [ "$(uki_image_sha256 "$file")" = "$expected_image_sha256" ] \
          && [ "$(uki_image_size "$file")" = "$expected_image_size" ]
      }

      # The installed UKIs are the bootable set. A slot that either one authenticates must never be
      # overwritten while it is the only slot that satisfies it; the slot-choice policy keeps the
      # last B/C-tested slot as a second guard.
      uki_digest_if_valid() {
        local file="$1"
        [ -r "$file" ] || return 1
        signature_valid "$file" || return 1
        uki_image_sha256 "$file"
      }

      find_declared_release_slot() {
        local slot
        matching_slot=""
        for slot in "''${slot_devices[@]}"; do
          if slot_has_release "$slot" "$expected_init" "$expected_image_sha256" "$expected_image_size"; then
            matching_slot="$slot"
            return 0
          fi
        done
        return 1
      }

      partlabel_of() {
        lsblk -dnro PARTLABEL "$1" 2>/dev/null | head -n1 | tr -d '\r\n'
      }

      head_hash_of() {
        head -c "$slot_head_bytes" "$1" | sha256sum | cut -d' ' -f1
      }

      # ── recorded state: one line per declared slot ────────────────────────────────────────────
      declare -A REC_REL=() REC_B=() REC_C=() REC_HEAD=()
      if [ -r "$slots_file" ]; then
        while IFS=$'\t' read -r sdev srel sb sc shead; do
          [ -n "''${sdev:-}" ] || continue
          REC_REL[$sdev]="''${srel:--}"
          REC_B[$sdev]="''${sb:-none}"
          REC_C[$sdev]="''${sc:-none}"
          REC_HEAD[$sdev]="''${shead:--}"
        done < "$slots_file"
      fi

      save_slot_state() {
        {
          for sdev in "''${slot_devices[@]}"; do
            printf '%s\t%s\t%s\t%s\t%s\n' \
              "$sdev" "''${REC_REL[$sdev]:--}" "''${REC_B[$sdev]:-none}" "''${REC_C[$sdev]:-none}" "''${REC_HEAD[$sdev]:--}"
          done
        } > "$slots_file.new"
        mv -f "$slots_file.new" "$slots_file"
        sync "$slots_file" 2>/dev/null || true
      }

      # A recorded B/C result belongs to the release the record names, never to whatever bytes sit
      # in the slot now. When the record names another release (or none), the slot holds a release
      # that has not been tested: a write that died after dd but before the record was saved (the
      # next run then found the new release in the slot and kept the older release's "pass" for it,
      # although B never ran), a changed declaration, a medium whose state was lost. The old results
      # do not carry over. Returns 0 when it forgot something, so the caller can announce B for the
      # new release.
      forget_results_of_other_release() {
        local sdev="$1"
        [ "''${REC_REL[$sdev]:--}" != "$expected_image_sha256" ] || return 1
        REC_B[$sdev]=none
        REC_C[$sdev]=none
        return 0
      }

      stage_ukis() {
        mkdir -p "$staged_dir"
        ${if signEnabled then ''
        [ -r ${escape dbKey} ] && [ -r ${escape dbCert} ] || {
          echo "nixrescue-reconcile-${name}: runtime db signing material is unavailable" >&2
          return 1
        }
        sbsign --key ${escape dbKey} --cert ${escape dbCert} \
          --output "$staged_dir/${espFileName}.new" "$unsigned_uki"
        mv -f "$staged_dir/${espFileName}.new" "$staged_dir/${espFileName}"
        signature_valid "$staged_dir/${espFileName}" || {
          echo "nixrescue-reconcile-${name}: the newly signed UKI did not verify" >&2
          return 1
        }
        '' else ''
        cp --reflink=auto "$unsigned_uki" "$staged_dir/${espFileName}.new"
        mv -f "$staged_dir/${espFileName}.new" "$staged_dir/${espFileName}"
        ''}
        uki_matches_declared_release "$staged_dir/${espFileName}" || {
          echo "nixrescue-reconcile-${name}: UKI and image release metadata disagree" >&2
          return 1
        }
        ${lib.optionalString selfTestEnabled (''
        ${if signEnabled then ''
        sbsign --key ${escape dbKey} --cert ${escape dbCert} \
          --output "$staged_dir/${stEntryId}.new" "$unsigned_selftest_uki"
        mv -f "$staged_dir/${stEntryId}.new" "$staged_dir/${stEntryId}"
        signature_valid "$staged_dir/${stEntryId}" || {
          echo "nixrescue-reconcile-${name}: the newly signed self-test UKI did not verify" >&2
          return 1
        }
        '' else ''
        cp --reflink=auto "$unsigned_selftest_uki" "$staged_dir/${stEntryId}.new"
        mv -f "$staged_dir/${stEntryId}.new" "$staged_dir/${stEntryId}"
        ''}
        uki_matches_declared_release "$staged_dir/${stEntryId}" || {
          echo "nixrescue-reconcile-${name}: self-test UKI and release metadata disagree" >&2
          return 1
        }
        uki_has_token "$staged_dir/${stEntryId}" "nixrescue.selftest" || {
          echo "nixrescue-reconcile-${name}: self-test UKI does not carry the nixrescue.selftest option" >&2
          return 1
        }
        '')}
      }

      pending_current() {
        [ -r "$pending_file" ] || return 1
        [ "$(sed -n 's/^release=//p' "$pending_file" | head -n1)" = "$expected_image_sha256" ] || return 1
        [ "$(sed -n 's/^device=//p' "$pending_file" | head -n1)" = "$1" ] || return 1
      }

      write_pending() {
        local dev="$1" label="$2"
        # The receiver may run every minute. Re-announcing the same pending test would restart the
        # VM on every tick (the path unit watches this file); only write when something changed.
        if [ -r "$pending_file" ] \
          && [ "$(sed -n 's/^release=//p' "$pending_file" | head -n1)" = "$expected_image_sha256" ] \
          && [ "$(sed -n 's/^device=//p' "$pending_file" | head -n1)" = "$dev" ]; then
          return 0
        fi
        # A test in progress holds vm.lock and has already CONSUMED pending-b (the vm tool renames
        # it before it can exit on any path), so the marker alone no longer proves it was announced.
        # Without this probe every receiver tick during a long VM boot would write the marker again
        # and start a second, deferring instance.
        if ! flock -n "$state_dir/vm.lock" true 2>/dev/null; then
          return 0
        fi
        {
          printf 'release=%s\n' "$expected_image_sha256"
          printf 'size=%s\n' "$expected_image_size"
          printf 'device=%s\n' "$dev"
          printf 'label=%s\n' "$label"
          printf 'uki=%s\n' "$staged_dir/${espFileName}"
          ${lib.optionalString selfTestEnabled ''
          printf 'uki_selftest=%s\n' "$staged_dir/${stEntryId}"
          ''}
          printf 'created=%s\n' "$(date -u +%FT%TZ)"
        } > "$pending_file.new"
        mv -f "$pending_file.new" "$pending_file"
        sync "$pending_file" 2>/dev/null || true
      }

      publish_pointer() {
        local label pointer_path pointer_dir
        label="$(partlabel_of "$matching_slot")"
        case "$label" in
          *[!A-Za-z0-9._-]*|"")
            echo "nixrescue-reconcile-${name}: cannot publish unsafe PARTLABEL for $matching_slot" >&2
            return 1
            ;;
        esac
        pointer_path="$esp${pointerFile}"
        pointer_dir="$(dirname "$pointer_path")"
        mkdir -p "$pointer_dir"
        printf '%s\n' "$label" > "$pointer_path.new"
        sync "$pointer_path.new"
        mv -f "$pointer_path.new" "$pointer_path"
        sync "$pointer_path"
      }

      record_release() {
        mkdir -p "$state_dir"
        printf '%s\n' "$declared_release" > "$state_dir/last-release.new"
        mv -f "$state_dir/last-release.new" "$state_dir/last-release"
        # The facts the cheap check compares, taken from what is on the media right now.
        local current_file="$esp_dir/${builtins.elemAt historyFiles 0}" label
        label="$(partlabel_of "$matching_slot")"
        {
          printf 'release=%s\n' "$declared_release"
          printf 'image_sha256=%s\n' "$expected_image_sha256"
          printf 'image_size=%s\n' "$expected_image_size"
          printf 'slot=%s\n' "$matching_slot"
          printf 'label=%s\n' "$label"
          printf 'esp_size=%s\n' "$(stat -c%s "$current_file")"
          printf 'esp_sha256=%s\n' "$(sha256sum "$current_file" | cut -d' ' -f1)"
          printf 'slot_head_sha256=%s\n' "$(head -c "$slot_head_bytes" "$matching_slot" | sha256sum | cut -d' ' -f1)"
        } > "$state_file.new"
        mv -f "$state_file.new" "$state_file"
      }

      # ── the exact slot table the policy reads ──────────────────────────────────────────────────
      published_slot="$(state_get slot || true)"
      pointer_label=""
      if [ -r "$esp${pointerFile}" ]; then
        pointer_label="$(tr -d ' \t\r\n' < "$esp${pointerFile}" 2>/dev/null || true)"
      fi
      current_release="$(uki_digest_if_valid "$esp_dir/${builtins.elemAt historyFiles 0}" || true)"
      current_size="$(uki_image_size "$esp_dir/${builtins.elemAt historyFiles 0}" 2>/dev/null || true)"
      previous_release=""
      previous_size=""
      ${lib.optionalString (historyKeep >= 2) ''
      previous_release="$(uki_digest_if_valid "$esp_dir/${builtins.elemAt historyFiles 1}" || true)"
      previous_size="$(uki_image_size "$esp_dir/${builtins.elemAt historyFiles 1}" 2>/dev/null || true)"
      ''}

      build_slot_table() {
        local out="$1" sdev real label rel b c prot mnt pres h recorded
        : > "$out"
        for sdev in "''${slot_devices[@]}"; do
          pres=no
          mnt=no
          rel="-"
          b=none
          c=none
          prot=no
          label=""
          if [ -b "$sdev" ]; then
            pres=yes
            real="$(readlink -f "$sdev")"
            label="$(partlabel_of "$real")"
            if ! findmnt -rn --source "$real" >/dev/null 2>&1; then mnt=yes; fi
            h="$(head_hash_of "$real")"
            recorded="''${REC_REL[$sdev]:--}"
            if [ -n "$recorded" ] && [ "$recorded" != "-" ] && [ "''${REC_HEAD[$sdev]:--}" = "$h" ]; then
              rel="$recorded"
              b="''${REC_B[$sdev]:-none}"
              c="''${REC_C[$sdev]:-none}"
            fi
            if [ -n "$current_release" ] && [ "$rel" = "$current_release" ]; then prot=yes; fi
            if [ -n "$previous_release" ] && [ "$rel" = "$previous_release" ]; then prot=yes; fi
            # The recorded release may be unknown (first pass on this medium). Protection is a
            # property of the BYTES the installed UKI authenticates, so prove it against them.
            if [ "$prot" = no ] && [ -n "$current_release" ] && [ -n "$current_size" ] \
              && slot_matches_image "$real" "$current_release" "$current_size"; then
              prot=yes
            fi
            if [ "$prot" = no ] && [ -n "$previous_release" ] && [ -n "$previous_size" ] \
              && slot_matches_image "$real" "$previous_release" "$previous_size"; then
              prot=yes
            fi
            if [ -n "$published_slot" ] && [ "$sdev" = "$published_slot" ]; then prot=yes; fi
            if [ -n "$pointer_label" ] && [ "$label" = "$pointer_label" ]; then prot=yes; fi
          fi
          printf 'device=%s label=%s release=%s b=%s c=%s protected=%s mountable=%s present=%s\n' \
            "$sdev" "''${label:-unknown}" "$rel" "$b" "$c" "$prot" "$mnt" "$pres" >> "$out"
        done
      }

      mkdir -p "$esp_dir"
      current="$esp_dir/${builtins.elemAt historyFiles 0}"
      valid_old=()
      protected_hash=()
      protected_size=()
      index=0
      for filename in "''${history_files[@]}"; do
        file="$esp_dir/$filename"
        if valid_entry "$file"; then
          cp --reflink=auto "$file" "$work/old-$index.efi"
          valid_old+=("$work/old-$index.efi")
          if [ "$index" -lt 2 ]; then
            protected_hash+=("$(uki_image_sha256 "$file")")
            protected_size+=("$(uki_image_size "$file")")
          fi
        elif [ -e "$file" ]; then
          echo "nixrescue-reconcile-${name}: ignoring invalid history entry $file" >&2
        fi
        index=$((index + 1))
      done

      install_staged_ukis() {
        sources=("$staged_dir/${espFileName}")
        seen="$expected_init"
        for old in "''${valid_old[@]}"; do
          init="$(uki_init "$old")"
          case " $seen " in *" $init "*) continue ;; esac
          sources+=("$old")
          seen="$seen $init"
        done
        while [ "''${#sources[@]}" -lt ${toString historyKeep} ]; do
          sources+=("$staged_dir/${espFileName}")
        done

        install_one() {
          local source="$1" target="$2" available size
          size="$(stat -c%s "$source")"
          available="$(df -B1 --output=avail "$esp_dir" | tail -n1 | tr -d '[:space:]')"
          [ "$size" -le "$available" ] || {
            echo "nixrescue-reconcile-${name}: ESP lacks $size bytes of atomic staging room ($available free)" >&2
            return 1
          }
          install -m0644 "$source" "$target.new"
          sync "$target.new"
          mv -f "$target.new" "$target"
          sync "$target"
        }

        # Oldest first, current last. A/B/C keeps the current and previous slots untouched throughout.
        for ((index=${toString (historyKeep - 1)}; index >= 0; index--)); do
          case "$index" in
            ${lib.concatMapStringsSep "\n            " (index: "${toString index}) filename=${escape (builtins.elemAt historyFiles index)} ;;") (lib.range 0 (historyKeep - 1))}
          esac
          install_one "''${sources[$index]}" "$esp_dir/$filename"
        done
      }

      if uki_matches_declared_release "$current" && find_declared_release_slot; then
        # The declared release is installed and present. With the VM gate on, a slot that has not
        # passed B must still not be preferred; the current UKI and pointer stay as they are.
        label="$(partlabel_of "$matching_slot")"
        ${lib.optionalString stVmGate ''
        if [ "''${REC_B[$matching_slot]:-none}" != pass ]; then
          if [ "''${REC_B[$matching_slot]:-none}" = fail ]; then
            save_slot_state
            echo "nixrescue-reconcile-${name}: the VM boot test (B) failed for this release on $matching_slot; the installed rescue stays as it is"
            exit 0
          fi
          if ! pending_current "$matching_slot"; then
            stage_ukis
            write_pending "$matching_slot" "$label"
          fi
          REC_REL[$matching_slot]="$expected_image_sha256"
          REC_HEAD[$matching_slot]="$(head_hash_of "$matching_slot")"
          REC_B[$matching_slot]=pending
          [ -n "''${REC_C[$matching_slot]:-}" ] || REC_C[$matching_slot]=none
          save_slot_state
          echo "nixrescue-reconcile-${name}: release is written to $matching_slot; waiting for the VM boot test (B) before publishing"
          exit 0
        fi
        ''}
        publish_pointer
        record_release
        echo "nixrescue-reconcile-${name}: release already coherent: $declared_release"
        exit 0
      fi

      if ! find_declared_release_slot; then
        # ── choose the slot: never the only tested one, never an installed UKI's slot ─────────
        ${lib.optionalString (updateMode == "atomic-slots") ''
        build_slot_table "$work/slots.table"
        decision="$(sc_choose_write "$work/slots.table" "$expected_image_sha256")"
        case "$decision" in
          present\ *)
            # The table believed the release was present, but the full digest check above did not.
            # The content changed outside this reconciler: forget that slot's record and re-decide.
            present_dev="''${decision#present }"
            REC_REL[$present_dev]="-"
            REC_HEAD[$present_dev]="-"
            REC_B[$present_dev]=none
            REC_C[$present_dev]=none
            build_slot_table "$work/slots.table"
            decision="$(sc_choose_write "$work/slots.table" "$expected_image_sha256")"
            ;;
        esac
        case "$decision" in
          write\ *) target_slot="''${decision#write }" ;;
          *)
            echo "nixrescue-reconcile-${name}: ''${decision#blocked }" >&2
            echo "nixrescue-reconcile-${name}: refusing to destroy the tested rescue; nothing written" >&2
            exit 1
            ;;
        esac
        ''}

        ${if updateMode == "in-place" then ''
        target_slot=${escape (builtins.head slots)}
        [ -b "$target_slot" ] || {
          echo "nixrescue-reconcile-${name}: the declared single slot is not a block device: $target_slot" >&2
          exit 1
        }
        echo "nixrescue-reconcile-${name}: one-slot medium; rewriting $target_slot in place (no on-medium rollback)"
        '' else ''
        echo "nixrescue-reconcile-${name}: writing new release to inactive $target_slot"
        ''}
        if findmnt -rn --source "$(readlink -f "$target_slot")" >/dev/null 2>&1; then
          echo "nixrescue-reconcile-${name}: refusing to rewrite mounted slot $target_slot" >&2
          exit 1
        fi
        device_size="$(blockdev --getsize64 "$target_slot")"
        [ "$expected_image_size" -le "$device_size" ] || {
          echo "nixrescue-reconcile-${name}: image is $expected_image_size bytes, $target_slot holds $device_size" >&2
          exit 1
        }
        dd if="$image" of="$target_slot" bs=4M conv=fsync status=progress
        device_hash="$(head -c "$expected_image_size" "$target_slot" | sha256sum | cut -d' ' -f1)"
        [ "$expected_image_sha256" = "$device_hash" ] || {
          echo "nixrescue-reconcile-${name}: read-back hash mismatch on $target_slot" >&2
          exit 1
        }
        slot_hash_cache=()
        slot_has_release "$target_slot" "$expected_init" "$expected_image_sha256" "$expected_image_size" || {
          echo "nixrescue-reconcile-${name}: written slot does not contain $expected_init" >&2
          exit 1
        }
        matching_slot="$target_slot"

        # The write happened. Record what the slot holds, and keep the installed rescue exactly as
        # it was until the release proves it boots from this slot (B) or the medium is in-place.
        REC_REL[$target_slot]="$expected_image_sha256"
        REC_HEAD[$target_slot]="$(head_hash_of "$target_slot")"
        REC_B[$target_slot]=pending
        REC_C[$target_slot]=none

        ${lib.optionalString stVmGate ''
        target_label="$(partlabel_of "$target_slot")"
        stage_ukis
        write_pending "$target_slot" "$target_label"
        save_slot_state
        echo "nixrescue-reconcile-${name}: wrote $declared_release to $target_slot; the installed rescue is unchanged until the VM boot test (B) passes"
        exit 0
        ''}
        ${lib.optionalString (stVm != null && !stVmGate) ''
        # In-place: there is no inactive slot to gate, but the write is still booted in QEMU/KVM
        # and the result recorded per release. Publication proceeds: the old slot is already gone.
        target_label="$(partlabel_of "$target_slot")"
        stage_ukis
        write_pending "$target_slot" "$target_label"
        save_slot_state
        ''}
      else
        # The slot already holds the declared release (an earlier run wrote it and died before the
        # record was saved). What the record says about B and C was measured on another release.
        target_slot="$matching_slot"
        ${if stVm != null && !stVmGate then ''
        if forget_results_of_other_release "$target_slot"; then release_changed=yes; else release_changed=no; fi
        '' else ''
        forget_results_of_other_release "$target_slot" || true
        ''}
        REC_REL[$target_slot]="$expected_image_sha256"
        REC_HEAD[$target_slot]="$(head_hash_of "$target_slot")"
        ${lib.optionalString (stVm != null && !stVmGate) ''
        # In-place: no gate in front of publication (the old slot is already gone), but B still has
        # to run for THIS release and be recorded. Announce it as the fresh write path does.
        if [ "$release_changed" = yes ]; then
          target_label="$(partlabel_of "$target_slot")"
          stage_ukis
          write_pending "$target_slot" "$target_label"
          REC_B[$target_slot]=pending
          save_slot_state
        fi
        ''}
        ${lib.optionalString stVmGate ''
        target_label="$(partlabel_of "$target_slot")"
        if [ "''${REC_B[$target_slot]:-none}" != pass ]; then
          if [ "''${REC_B[$target_slot]:-none}" = fail ]; then
            save_slot_state
            echo "nixrescue-reconcile-${name}: the VM boot test (B) failed for this release on $target_slot; the installed rescue stays as it is"
            exit 0
          fi
          if ! pending_current "$target_slot"; then
            stage_ukis
            write_pending "$target_slot" "$target_label"
          fi
          REC_B[$target_slot]=pending
          [ -n "''${REC_C[$target_slot]:-}" ] || REC_C[$target_slot]=none
          save_slot_state
          echo "nixrescue-reconcile-${name}: release is written to $target_slot; waiting for the VM boot test (B) before publishing"
          exit 0
        fi
        ''}
      fi

      # ── publish: the new UKI and the pointer move only now ───────────────────────────────────
      stage_ukis
      ${lib.optionalString stVmGate ''
      build_slot_table "$work/slots.table"
      pointer_decision="$(sc_choose_pointer "$work/slots.table" "$expected_image_sha256")"
      case "$pointer_decision" in
        move\ "$target_slot") ;;
        *)
          echo "nixrescue-reconcile-${name}: internal error: the pointer policy refused the B-passed slot $target_slot ($pointer_decision)" >&2
          exit 1
          ;;
      esac
      ''}
      matching_slot="$target_slot"
      install_staged_ukis
      publish_pointer
      record_release
      REC_REL[$target_slot]="$expected_image_sha256"
      REC_HEAD[$target_slot]="$(head_hash_of "$target_slot")"
      ${lib.optionalString stVmGate ''
      [ "''${REC_B[$target_slot]:-none}" = pass ] || REC_B[$target_slot]=none
      ''}
      ${lib.optionalString (stVm != null && !stVmGate) ''
      # In-place B: the result is still pending until the VM tool records it.
      case "''${REC_B[$target_slot]:-none}" in
        pass|fail) ;;
        *) REC_B[$target_slot]=pending ;;
      esac
      ''}
      save_slot_state
      ${lib.optionalString stVmGate ''
      rm -f "$pending_file" "$staged_dir/${espFileName}" "$staged_dir/${stEntryId}"
      ''}
      echo "nixrescue-reconcile-${name}: published coherent release $declared_release"
    '';
  };

  recordTool = pkgs.writeShellApplication {
    name = "nixrescue-selftest-record-${name}";
    runtimeInputs = [ pkgs.coreutils pkgs.util-linux pkgs.jq pkgs.gnugrep ];
    text = ''
      set -euo pipefail
      esp=${escape espMountPoint}
      state_dir=${escape stateDirLiteral}
      slots_file="$state_dir/slots"
      selftest_dir="$state_dir/selftest"
      results="$esp${escape stResultsDir}"
      slot_devices=(${slotDevicesBash})
      [ -d "$esp" ] || exit 0
      mkdir -p "$state_dir" "$selftest_dir"
      [ -d "$results" ] || exit 0

      exec 9>"$state_dir/lock"
      flock -w 120 9

      declare -A REC_REL=() REC_B=() REC_C=() REC_HEAD=()
      if [ -r "$slots_file" ]; then
        while IFS=$'\t' read -r sdev srel sb sc shead; do
          [ -n "''${sdev:-}" ] || continue
          REC_REL[$sdev]="''${srel:--}"
          REC_B[$sdev]="''${sb:-none}"
          REC_C[$sdev]="''${sc:-none}"
          REC_HEAD[$sdev]="''${shead:--}"
        done < "$slots_file"
      fi

      partlabel_of() { lsblk -dnro PARTLABEL "$1" 2>/dev/null | head -n1 | tr -d '\r\n'; }
      head_hash_of() { head -c 4194304 "$1" | sha256sum | cut -d' ' -f1; }
      changed=no

      for f in "$results"/*.json; do
        [ -f "$f" ] || continue
        rel="$(jq -r '.release // empty' "$f" 2>/dev/null || true)"
        case "$rel" in *[!0-9a-f]*|"") continue ;; esac
        [ "''${#rel}" -eq 64 ] || continue
        passed="$(jq -r 'if .passed then "pass" else "fail" end' "$f" 2>/dev/null || true)"
        [ "$passed" = pass ] || passed=fail
        label="$(jq -r '.slot.label // empty' "$f" 2>/dev/null || true)"

        install -m0644 "$f" "$selftest_dir/$rel.json.new"
        mv -f "$selftest_dir/$rel.json.new" "$selftest_dir/$rel.json"
        changed=yes

        matched=""
        for sdev in "''${slot_devices[@]}"; do
          [ -b "$sdev" ] || continue
          if [ -n "$label" ] && [ "$(partlabel_of "$sdev")" = "$label" ]; then
            matched="$sdev"
            break
          fi
        done
        if [ -z "$matched" ]; then
          for sdev in "''${slot_devices[@]}"; do
            [ -b "$sdev" ] || continue
            if [ "''${REC_REL[$sdev]:--}" = "$rel" ]; then
              matched="$sdev"
              break
            fi
          done
        fi
        [ -n "$matched" ] || continue
        REC_REL[$matched]="$rel"
        REC_HEAD[$matched]="$(head_hash_of "$matched")"
        REC_C[$matched]="$passed"
      done

      if [ "$changed" = yes ]; then
        {
          for sdev in "''${slot_devices[@]}"; do
            printf '%s\t%s\t%s\t%s\t%s\n' \
              "$sdev" "''${REC_REL[$sdev]:--}" "''${REC_B[$sdev]:-none}" "''${REC_C[$sdev]:-none}" "''${REC_HEAD[$sdev]:--}"
          done
        } > "$slots_file.new"
        mv -f "$slots_file.new" "$slots_file"
      fi
    '';
  };

  armTool = pkgs.writeShellApplication {
    name = "nixrescue-selftest-arm-${name}";
    runtimeInputs = [ pkgs.coreutils pkgs.util-linux pkgs.binutils pkgs.jq pkgs.gnugrep pkgs.systemd ]
      ++ lib.optionals signEnabled [ pkgs.sbsigntool ];
    text = ''
      set -euo pipefail
      ${lib.optionalString (!selfTestEnabled) ''
      exit 0
      ''}
      esp=${escape espMountPoint}
      state_dir=${escape stateDirLiteral}
      entry=${escape stEntryId}
      ${lib.optionalString selfTestEnabled ''
      declared_release=${escape (toString release)}
      declared_digest="$(tr -d '\r\n' < "$declared_release/image-sha256")"
      current="$esp/EFI/Linux/${espFileName}"
      [ -r "$current" ] || exit 0
      [ -d "$esp/EFI/Linux" ] || exit 0
      # The UKI command line is read through a file here; without the directory every read fails
      # and the tool would exit 0 without arming.
      mkdir -p "$state_dir"

      uki_cmdline() {
        local file="$1" section="$state_dir/cmdline-arm-$RANDOM" rewritten="$state_dir/objcopy-arm-$RANDOM"
        [ -r "$file" ] || return 1
        [ "$(head -c2 "$file")" = MZ ] || return 1
        objcopy --dump-section ".cmdline=$section" "$file" "$rewritten" >/dev/null 2>&1 || { rm -f "$rewritten"; return 1; }
        rm -f "$rewritten"
        tr -d '\000' < "$section"
        rm -f "$section"
      }
      uki_parameter() {
        local command_line argument found=""
        command_line="$(uki_cmdline "$1")" || return 1
        for argument in $command_line; do
          if [ "''${argument%%=*}" = "$2" ]; then found="''${argument#*=}"; fi
        done
        [ -n "$found" ] || return 1
        printf '%s\n' "$found"
      }
      signature_valid() {
        ${if signEnabled then ''
        sbverify --cert ${escape (if dbCert == null then "/nonexistent" else dbCert)} "$1" >/dev/null 2>&1
        '' else ''
        [ "$(head -c2 "$1")" = MZ ]
        ''}
      }

      signature_valid "$current" || { echo "nixrescue-selftest-arm-${name}: the installed rescue UKI does not verify" >&2; exit 1; }
      installed="$(uki_parameter "$current" nixrescue.imageSha256)" || exit 0
      [ "$installed" = "$declared_digest" ] || exit 0

      # Arm once per boot, not once per receiver tick (the receiver runs every minute).
      # The armed record is "<release> <boot id that armed> <sha256 of the release's ESP result
      # at arming time, or ->".
      boot_id="$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo unknown)"
      armed_file="$state_dir/armed"
      results_dir="$esp"${escape stResultsDir}
      result_file="$results_dir/$installed.json"
      result_hash() {
        if [ -f "$result_file" ]; then sha256sum "$result_file" | cut -d' ' -f1; else printf '%s' -; fi
      }
      # The one-shot this tool set and systemd-boot has not consumed yet (systemd-boot deletes the
      # variable when it boots the entry). The variable is 4 attribute bytes, then UTF-16LE.
      oneshot_pending() {
        local var=/sys/firmware/efi/efivars/LoaderEntryOneShot-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f
        [ -r "$var" ] && [ "$(tail -c +5 "$var" | tr -d '\000')" = "$entry" ]
      }
      armed_release="" armed_boot="" armed_result=""
      if [ -r "$armed_file" ]; then
        read -r armed_release armed_boot armed_result < "$armed_file" || true
      fi
      if [ "$armed_release" = "$installed" ] && [ "$armed_boot" = "$boot_id" ]; then
        exit 0
      fi

      # A self-test boot that left NO new result is a failure, not "not tested yet": systemd-boot
      # consumed the one-shot (so the rescue was entered), yet the release's result on the ESP is
      # byte-identical to the one present when this tool armed it. That is a hang or a power loss
      # before the rescue could write its started record (a hang after it leaves that record, which
      # already says failed). An armed record without the third field predates this rule and is
      # not judged.
      if [ "$armed_release" = "$installed" ] && [ -n "$armed_result" ] && [ "$armed_boot" != "$boot_id" ] \
        && ! oneshot_pending && [ "$(result_hash)" = "$armed_result" ]; then
        mkdir -p "$results_dir" "$state_dir/selftest"
        jq -cn --arg release "$installed" --arg armed_boot "$armed_boot" --arg now "$(date -u +%FT%TZ)" \
          '{schema: "nixrescue-selftest-v1", release: $release, release_size: 0, init: "",
            started: "unknown", finished: $now, duration_ms: 0, passed: false, synthetic: true,
            slot: {device: "", label: "", mode: ""}, boot_id: "",
            checks: {completed: {ok: false, ms: 0,
              detail: ("the self-test boot armed in boot " + $armed_boot + " left no result: it hung, crashed or lost power before its first write (the one-shot was consumed); recorded by the main system")}}}' \
          > "$results_dir/.$installed.json.tmp"
        sync "$results_dir/.$installed.json.tmp"
        mv -f "$results_dir/.$installed.json.tmp" "$result_file"
        install -m0644 "$result_file" "$state_dir/selftest/$installed.json.new"
        mv -f "$state_dir/selftest/$installed.json.new" "$state_dir/selftest/$installed.json"
        echo "nixrescue-selftest-arm-${name}: the self-test boot of $installed (armed in boot $armed_boot) left no result; recorded as failed" >&2
      fi

      if [ -r "$state_dir/selftest/$installed.json" ] \
        && [ "$(jq -r '.passed // false' "$state_dir/selftest/$installed.json" 2>/dev/null)" = true ]; then
        # The installed release already passed the real-hardware self-test: no arming, and the
        # transient self-test UKI can go (its one-shot, if any, was consumed by this very boot).
        # An empty ID removes the variable; without an argument bootctl refuses, which the old
        # `|| true` hid (a pending one-shot then pointed at the removed entry).
        rm -f "$esp/EFI/Linux/$entry" "$armed_file"
        bootctl --esp-path="$esp" set-oneshot "" >/dev/null 2>&1 || true
        exit 0
      fi

      src="$declared_release/uki-selftest.efi"
      [ -r "$src" ] || { echo "nixrescue-selftest-arm-${name}: release has no self-test UKI" >&2; exit 1; }
      entry_bytes="$(stat -c%s "$src")"
      entry_avail="$(df -B1 --output=avail "$esp/EFI/Linux" | tail -n1 | tr -d '[:space:]')"
      [ "$entry_bytes" -le "$entry_avail" ] || {
        echo "nixrescue-selftest-arm-${name}: ESP lacks $entry_bytes bytes for the self-test UKI ($entry_avail free); not arming" >&2
        exit 1
      }
      ${if signEnabled then ''
      sbsign --key ${escape dbKey} --cert ${escape dbCert} \
        --output "$esp/EFI/Linux/$entry.new" "$src"
      '' else ''
      cp --reflink=auto "$src" "$esp/EFI/Linux/$entry.new"
      ''}
      signature_valid "$esp/EFI/Linux/$entry.new" || {
        echo "nixrescue-selftest-arm-${name}: the self-test UKI did not verify" >&2
        rm -f "$esp/EFI/Linux/$entry.new"
        exit 1
      }
      sync "$esp/EFI/Linux/$entry.new"
      mv -f "$esp/EFI/Linux/$entry.new" "$esp/EFI/Linux/$entry"
      sync "$esp/EFI/Linux/$entry"
      bootctl --esp-path="$esp" set-oneshot "$entry" || {
        echo "nixrescue-selftest-arm-${name}: could not arm the one-shot self-test entry $entry" >&2
        exit 1
      }
      printf '%s %s %s\n' "$installed" "$boot_id" "$(result_hash)" > "$armed_file.new"
      mv -f "$armed_file.new" "$armed_file"
      echo "nixrescue-selftest-arm-${name}: next boot is the rescue self-test once (entry $entry); release $installed has no passed self-test yet"
      ''}
    '';
  };

  vmTool = pkgs.writeShellApplication {
    name = "nixrescue-selftest-vm-${name}";
    runtimeInputs = [ pkgs.coreutils pkgs.util-linux pkgs.gnugrep ] ++ stVmPath;
    text = ''
      set -euo pipefail
      state_dir=${escape stateDirLiteral}
      slots_file="$state_dir/slots"
      pending_file="$state_dir/pending-b"
      slot_devices=(${slotDevicesBash})
      reconciler=${escape "${reconciler}/bin/nixrescue-reconcile-${name}"}

      # The host's path unit watches $pending_file with PathExists=, never the state directory:
      # the receiver writes in that directory every minute (its lock file, the slot state, arm's
      # temporary files), and a PathChanged watch there started this unit for every one of those
      # writes while nothing was pending. The unit then exited at once, the next receiver tick
      # fired it again, until the service start limit was hit and both units failed. PathExists re-triggers for as long as the path exists, so this tool must
      # clear the condition before it can exit on ANY path, including an early one. The atomic
      # rename is the claim: exactly one instance wins it; a loser exits 0 and the reconciler
      # re-announces the write on its next tick.
      [ -r "$pending_file" ] || exit 0
      claim="$state_dir/pending-b.running.$$"
      mv -f "$pending_file" "$claim" 2>/dev/null || exit 0

      # A run cut short by a stop (a system switch that changes this unit, a manual stop, a crash)
      # is not a test result: the gate was killed, nothing was recorded, and the consumed marker
      # would otherwise leave the slot "pending" forever with no trigger. Put the trigger back as
      # the script leaves; the path unit or the timer then runs the gate again. A normal end --
      # pass, fail, defer or stale -- clears the claim and does not restore it: `restore` stays
      # "no" until the gate is actually about to run.
      work=""
      restore=no
      cleanup() {
        if [ "$restore" = yes ] && [ -e "$claim" ]; then
          mv -f "$claim" "$pending_file" 2>/dev/null || true
        fi
        rm -f "$claim"
        [ -z "$work" ] || rm -rf "$work"
      }
      trap cleanup EXIT
      trap 'exit 143' TERM
      trap 'exit 130' INT

      ${lib.optionalString (stVm == null) ''
      exit 0
      ''}
      ${lib.optionalString (stVm != null) ''
      pending_get() { sed -n "s/^$1=//p" "$claim" | head -n1; }
      release="$(pending_get release)"
      size="$(pending_get size)"
      device="$(pending_get device)"
      label="$(pending_get label)"
      uki="$(pending_get uki)"
      [ -n "$release" ] && [ -n "$device" ] && [ -n "$uki" ] || {
        echo "nixrescue-selftest-vm-${name}: pending file is incomplete" >&2
        exit 1
      }

      # ONE VM at a time. The path unit and the receiver's own `maintain` both start this
      # tool for the same pending write; without this lock two QEMU boots run, and the one
      # that then waits on the state lock while the other reconciles a 660 MB USB slot can
      # time out and fail the whole receiver for a successful test. The loser defers: the
      # winner records the result and publishes, and the next trigger sees no pending file.
      exec 8>"$state_dir/vm.lock"
      if ! flock -n 8; then
        echo "nixrescue-selftest-vm-${name}: another VM boot test is already running; deferring to it"
        exit 0
      fi

      exec 9>"$state_dir/lock"
      flock -w 300 9
      tested=no
      if [ -r "$slots_file" ]; then
        while IFS=$'\t' read -r sdev srel sb sc shead; do
          if [ "$sdev" = "$device" ] && [ "$srel" = "$release" ] && [ "$sb" = pending ]; then
            tested=yes
          fi
        done < "$slots_file"
      fi
      [ "$tested" = yes ] || exit 0
      flock -u 9
      exec 9>&-

      work="$(mktemp -d -t nixrescue-vm-${name}-XXXXXX)"

      rc=0
      restore=yes
      ${escape (if stVmCommand == null then "false" else stVmCommand)} \
        --release "$release" --size "$size" --device "$device" --label "$label" --uki "$uki" \
        --work "$work" --timeout ${toString stVmTimeoutSec} \
        ${lib.optionalString stVmGate ''--vault "$state_dir/test-vault.img" ''}|| rc=$?
      restore=no

      exec 9>"$state_dir/lock"
      flock -w 300 9
      declare -A REC_REL=() REC_B=() REC_C=() REC_HEAD=()
      if [ -r "$slots_file" ]; then
        while IFS=$'\t' read -r sdev srel sb sc shead; do
          [ -n "''${sdev:-}" ] || continue
          REC_REL[$sdev]="''${srel:--}"
          REC_B[$sdev]="''${sb:-none}"
          REC_C[$sdev]="''${sc:-none}"
          REC_HEAD[$sdev]="''${shead:--}"
        done < "$slots_file"
      fi
      if [ "$rc" = 0 ]; then
        REC_B[$device]=pass
        echo "nixrescue-selftest-vm-${name}: B passed for release $release on $label"
      else
        REC_B[$device]=fail
        echo "nixrescue-selftest-vm-${name}: B FAILED for release $release on $label" >&2
      fi
      REC_REL[$device]="$release"
      {
        for sdev in "''${slot_devices[@]}"; do
          [ -n "''${REC_REL[$sdev]:-}" ] || continue
          printf '%s\t%s\t%s\t%s\t%s\n' \
            "$sdev" "''${REC_REL[$sdev]:--}" "''${REC_B[$sdev]:-none}" "''${REC_C[$sdev]:-none}" "''${REC_HEAD[$sdev]:--}"
        done
      } > "$slots_file.new"
      mv -f "$slots_file.new" "$slots_file"
      rm -f "$claim"
      flock -u 9
      exec 9>&-

      [ "$rc" = 0 ] || exit 1
      # Publish now rather than waiting for the next receiver tick. Arm the next natural
      # reboot here too: this tool may be the path unit's instance (the receiver's maintain
      # deferred to it), and an arm that ran before publication would have seen the old
      # installed release and done nothing.
      "$reconciler"
      "${armTool}/bin/nixrescue-selftest-arm-${name}"
      ''}
    '';
  };

  # Refresh the sealed WiFi credential the self-test consumes. sops is the only source of truth:
  # the PSK and the PCR policy key are read from the encrypted bundle at run time, never stored
  # decrypted. The TPM-sealed credential is a derived delivery copy bound to the installed
  # self-test UKI's PCR 11 through a signed PCR policy, so an unchanged UKI keeps working across
  # reboots without touching sops; a changed UKI (or a cleared TPM) is re-sealed here and an
  # unrefreshed one is reported by the self-test as "WiFi credential stale — re-seal pending".
  wifiTool = if !stWifiEnabled then null else
  pkgs.writeShellApplication {
    name = "nixrescue-wifi-seal-${name}";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.gnused
      pkgs.jq
      pkgs.sops
      pkgs.openssl
      pkgs.systemd
      pkgs.binutils
      pkgs.util-linux
      pkgs.diffutils
    ];
    text = ''
      set -euo pipefail
      umask 077

      esp=${escape espMountPoint}
      credential_name=${escape stWifiCredentialName}
      credential_dir=${escape stWifiCredentialDir}
      ssid=${escape stWifiSsid}
      sops_file=${escape (toString stWifiSopsFile)}
      pcr_key_file=${escape (toString stWifiPcrKeyFile)}
      public_key=${escape (toString stWifiPcrPublicKey)}
      age_key=${escape stWifiSopsAgeKeyFile}
      measure=${escape "${pkgs.systemd}/lib/systemd/systemd-measure"}

      work="$(mktemp -d /run/nixrescue-wifi-seal.XXXXXX)"
      cleanup() {
        find "$work" -type f -exec shred -u {} \; 2>/dev/null || true
        rm -rf "$work"
      }
      trap cleanup EXIT

      [ -d "$esp" ] || { echo "nixrescue-wifi-seal-${name}: ESP mount $esp is absent" >&2; exit 1; }
      [ -r "$public_key" ] || { echo "nixrescue-wifi-seal-${name}: PCR policy public key $public_key is absent" >&2; exit 1; }
      [ -r "$sops_file" ] || { echo "nixrescue-wifi-seal-${name}: sops bundle $sops_file is absent" >&2; exit 1; }
      [ -r "$pcr_key_file" ] || { echo "nixrescue-wifi-seal-${name}: PCR policy key bundle $pcr_key_file is absent" >&2; exit 1; }
      if [ -n "$age_key" ]; then
        export SOPS_AGE_KEY_FILE="$age_key"
      fi

      # The file the one-shot entry actually boots. No entry means the release already passed C
      # (the arm tool removed it); there is nothing to seal for.
      uki="$esp/EFI/Linux/${stEntryId}"
      if [ ! -r "$uki" ]; then
        echo "nixrescue-wifi-seal-${name}: no self-test UKI is installed; nothing to seal"
        exit 0
      fi

      credential="$esp$credential_dir/$credential_name.cred"
      signature="$esp$credential_dir/$credential_name.pcr-signature.json"
      public_dest="$esp$credential_dir/$credential_name.pcr-public-key.pem"
      state_file="$esp$credential_dir/$credential_name.seal.json"

      # TPM health and state detector. The canary is PERSISTED: a cleared TPM makes the old
      # ciphertext undecryptable, and a changed main UKI changes the fixed PCR 11 it was sealed
      # against. Both mean "re-seal now". A fresh canary would always decrypt right after being
      # sealed and would not notice a TPM clear, so it must survive across runs.
      canary="$esp$credential_dir/$credential_name.canary.cred"
      canary_ok=no
      if [ -s "$canary" ] \
        && systemd-creds decrypt --tpm2-device=auto --name="$credential_name-canary" \
          "$canary" "$work/canary.out" 2>/dev/null \
        && [ "$(cat "$work/canary.out")" = "nixrescue-wifi-canary-v1" ]; then
        canary_ok=yes
      fi

      uki_sha="$(sha256sum "$uki" | cut -d' ' -f1)"
      public_sha="$(sha256sum "$public_key" | cut -d' ' -f1)"
      unchanged=no
      if [ "$canary_ok" = yes ] && [ -r "$state_file" ] && [ -s "$credential" ] && [ -s "$signature" ] \
        && [ "$(jq -r '.schema // empty' "$state_file" 2>/dev/null)" = "nixrescue-wifi-seal-v1" ] \
        && [ "$(jq -r '.selftest_uki_sha256 // empty' "$state_file" 2>/dev/null)" = "$uki_sha" ] \
        && [ "$(jq -r '.pcr_public_key_sha256 // empty' "$state_file" 2>/dev/null)" = "$public_sha" ] \
        && [ "$(jq -r '.signature_sha256 // empty' "$state_file" 2>/dev/null)" = "$(sha256sum "$signature" | cut -d' ' -f1)" ]; then
        unchanged=yes
      fi
      if [ "$unchanged" = yes ]; then
        echo "nixrescue-wifi-seal-${name}: the sealed credential already matches the installed self-test UKI; unchanged"
        exit 0
      fi

      # The UKI's measured sections. systemd-stub measures every unified section it finds except
      # .pcrsig; systemd-measure hashes them the same way. The list comes from the PE header
      # because objcopy --dump-section exits 0 for an absent section. A multi-profile or
      # auto-selected section is measured by a choice made at boot that this calculation cannot
      # know: such a UKI is refused rather than sealed to a policy that can never match. The
      # QEMU self-test VM boots the built UKI through TPM-enabled OVMF and must unseal, so a
      # wrong calculation here cannot silently pass.
      uki_sections="$(objdump -h "$uki" | sed -n 's/^ *[0-9][0-9]* \(\.[^ ]*\) .*/\1/p')"
      for section in .profile .dtbauto .hwids .efifw; do
        if grep -qxF -- "$section" <<< "$uki_sections"; then
          echo "nixrescue-wifi-seal-${name}: the self-test UKI carries $section, whose PCR 11 measurement depends on a boot-time choice; refusing to seal" >&2
          exit 1
        fi
      done
      measure_args=()
      for section in linux osrel cmdline initrd ucode splash dtb uname sbat pcrpkey; do
        grep -qxF -- ".$section" <<< "$uki_sections" || continue
        objcopy --dump-section ".$section=$work/$section" "$uki" "$work/discard.efi" 2>/dev/null || true
        [ -e "$work/$section" ] || { echo "nixrescue-wifi-seal-${name}: could not extract .$section from the self-test UKI" >&2; exit 1; }
        measure_args+=("--$section=$work/$section")
      done
      [ -e "$work/linux" ] || { echo "nixrescue-wifi-seal-${name}: the self-test UKI has no .linux section" >&2; exit 1; }
      "$measure" calculate "''${measure_args[@]}" --bank=sha256 > "$work/measure.txt"
      mapfile -t pcr_values < <(sed -n 's/^11:sha256=//p' "$work/measure.txt")
      [ "''${#pcr_values[@]}" -eq 4 ] || { echo "nixrescue-wifi-seal-${name}: unexpected PCR 11 calculate output" >&2; exit 1; }

      # The PCR policy signing key lives (encrypted) in its own sops file, never in the rescue
      # bundle the image carries. The public key in the repository is the trust anchor the
      # self-test verifies against; deriving it here and comparing catches a mismatched sops key
      # before anything is written.
      sops --decrypt --output-type json "$pcr_key_file" 2>/dev/null \
        | jq -r '.wifi_pcr_private_key // empty' > "$work/pcr.key"
      [ -s "$work/pcr.key" ] || { echo "nixrescue-wifi-seal-${name}: $pcr_key_file carries no wifi_pcr_private_key" >&2; exit 1; }
      openssl pkey -in "$work/pcr.key" -pubout -out "$work/public.derived.pem" 2>/dev/null
      cmp -s "$work/public.derived.pem" "$public_key" || {
        echo "nixrescue-wifi-seal-${name}: the sops PCR key does not match $public_key" >&2
        exit 1
      }
      # Sign the ready phase only: the self-test service waits for systemd-pcrphase.service, so
      # the PCR 11 it decrypts under is exactly this phase. A single-entry signature makes the
      # encrypt/decrypt policy unambiguous. The rescue measures these phases because
      # nixrescue.selftest.wifi enables the systemd-pcrphase barriers in stage 1 and stage 2.
      "$measure" sign "''${measure_args[@]}" --bank=sha256 \
        --phase=enter-initrd:leave-initrd:sysinit:ready \
        --private-key="$work/pcr.key" --public-key="$public_key" > "$work/signature.json"

      # The PSK is read through a pipe from the same bundle and written only to the tmpfs work
      # directory for systemd-creds. It is never echoed and never lands on a persistent filesystem.
      psk="$(sops --decrypt --output-type json --extract '["wifi"]' "$sops_file" \
        | jq -r --arg ssid "$ssid" '.[] | select(.ssid == $ssid) | .psk')"
      case "$psk" in
        ""|*[![:print:]]*)
          echo "nixrescue-wifi-seal-${name}: the sops bundle carries no usable PSK for SSID $ssid" >&2
          exit 1
          ;;
      esac
      printf '%s' "$psk" > "$work/psk"
      unset psk

      systemd-creds encrypt --with-key=tpm2-with-public-key --tpm2-device=auto \
        --tpm2-public-key="$public_key" --tpm2-public-key-pcrs=11 \
        --tpm2-signature="$work/signature.json" --name="$credential_name" \
        "$work/psk" "$work/credential.new"
      chmod 0600 "$work/credential.new"

      # Negative binding check on the running main: the rescue UKI's signature must not unseal
      # this credential under the main system's PCR 11. A success here would mean the credential
      # is not actually bound to the self-test measurement, which is worse than a stale seal.
      if systemd-creds decrypt --tpm2-device=auto --name="$credential_name" \
          --tpm2-public-key="$public_key" --tpm2-signature="$work/signature.json" \
          "$work/credential.new" "$work/decrypted-on-main" >/dev/null 2>&1; then
        echo "nixrescue-wifi-seal-${name}: the sealed credential decrypts under the running main system; refusing it" >&2
        exit 1
      fi

      signature_sha="$(sha256sum "$work/signature.json" | cut -d' ' -f1)"
      jq -n \
        --arg schema "nixrescue-wifi-seal-v1" \
        --arg credential "$credential_name" \
        --arg ssid "$ssid" \
        --arg uki "$uki" \
        --arg uki_sha "$uki_sha" \
        --arg public_sha "$public_sha" \
        --arg signature_sha "$signature_sha" \
        --arg sealed_at "$(date -u +%FT%TZ)" \
        --arg initrd "''${pcr_values[0]}" \
        --arg leave "''${pcr_values[1]}" \
        --arg sysinit "''${pcr_values[2]}" \
        --arg ready "''${pcr_values[3]}" \
        '{schema: $schema, credential: $credential, ssid: $ssid, selftest_uki: $uki,
          selftest_uki_sha256: $uki_sha, pcr_bank: "sha256", pcr_index: 11,
          pcr11: {enter_initrd: $initrd, leave_initrd: $leave, sysinit: $sysinit, ready: $ready},
          pcr_public_key_sha256: $public_sha, signature_sha256: $signature_sha, sealed_at: $sealed_at}' \
        > "$work/state.json"

      # A fresh canary for the next run, sealed to the current main PCR 11 with the TPM alone.
      printf 'nixrescue-wifi-canary-v1' > "$work/canary.plain"
      systemd-creds encrypt --with-key=tpm2 --tpm2-device=auto --tpm2-pcrs=11 \
        --name="$credential_name-canary" "$work/canary.plain" "$work/canary.cred"
      systemd-creds decrypt --tpm2-device=auto --name="$credential_name-canary" \
        "$work/canary.cred" "$work/canary.check" 2>/dev/null
      cmp -s "$work/canary.plain" "$work/canary.check" || {
        echo "nixrescue-wifi-seal-${name}: the fresh TPM canary did not decrypt" >&2
        exit 1
      }

      install -d -m 0755 "$esp$credential_dir"
      install -m 0600 "$work/credential.new" "$credential.new"
      install -m 0600 "$work/canary.cred" "$canary.new"
      install -m 0644 "$work/signature.json" "$signature.new"
      install -m 0644 "$public_key" "$public_dest.new"
      install -m 0644 "$work/state.json" "$state_file.new"
      sync -f "$credential.new" "$signature.new" "$public_dest.new" "$state_file.new" 2>/dev/null || true
      mv -f "$credential.new" "$credential"
      mv -f "$canary.new" "$canary"
      mv -f "$signature.new" "$signature"
      mv -f "$public_dest.new" "$public_dest"
      mv -f "$state_file.new" "$state_file"
      sync -f "$esp$credential_dir" 2>/dev/null || true

      echo "nixrescue-wifi-seal-${name}: sealed the $ssid credential for the installed self-test UKI (PCR 11 ready=''${pcr_values[3]})"
      echo "nixrescue-wifi-seal-${name}: credential=$credential signature=$signature public_key=$public_dest"
    '';
  };

  maintainTool = pkgs.writeShellApplication {
    name = "nixrescue-maintain-${name}";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      set -euo pipefail
      ${lib.optionalString selfTestEnabled "${recordTool}/bin/nixrescue-selftest-record-${name}"}
      ${reconciler}/bin/nixrescue-reconcile-${name} "$@"
      ${lib.optionalString (stVm != null) "${vmTool}/bin/nixrescue-selftest-vm-${name}"}
      ${lib.optionalString selfTestEnabled "${armTool}/bin/nixrescue-selftest-arm-${name}"}
      ${lib.optionalString stWifiEnabled "${wifiTool}/bin/nixrescue-wifi-seal-${name}"}
    '';
  };

  # What runs after a successful normal boot: read the last self-test result off the ESP and arm the
  # next boot ONCE, only while the installed release still has no passed self-test. It never writes
  # a slot and never reboots anything.
  bootTool = pkgs.writeShellApplication {
    name = "nixrescue-selftest-boot-${name}";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      set -euo pipefail
      ${lib.optionalString selfTestEnabled "${recordTool}/bin/nixrescue-selftest-record-${name}"}
      ${lib.optionalString selfTestEnabled "${armTool}/bin/nixrescue-selftest-arm-${name}"}
      ${lib.optionalString stWifiEnabled "${wifiTool}/bin/nixrescue-wifi-seal-${name}"}
    '';
  };
in
reconciler // {
  passthru = (reconciler.passthru or { }) // {
    selfTest =
      if selfTestEnabled then {
        inherit recordTool armTool maintainTool bootTool vmTool;
        record = recordTool;
        arm = armTool;
        maintain = maintainTool;
        boot = bootTool;
        vm = vmTool;
        wifi = if stWifiEnabled then wifiTool else null;
      }
      else null;
  };
}
