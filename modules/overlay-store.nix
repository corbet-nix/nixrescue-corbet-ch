# modules/overlay-store.nix
#
# The squashfs+tmpfs overlay store arrangement this design record's own boot-flow describes: a
# read-only squashfs slot as the lower store, a tmpfs upper store, merged into the ordinary
# `/nix/store` path a switch_root'd system expects. THE MECHANISM IS NOT INVENTED HERE -- it is
# NixOS's own live-media machinery, the same `/nix/.ro-store` (squashfs) + `/nix/.rw-store` (tmpfs)
# + overlay `/nix/store` shape and the same `nix-path-registration`-driven database load
# `nixos/modules/installer/cd-dvd/iso-image.nix` and `nixos/lib/make-squashfs.nix` already use, and
# the exact shape `../../checks/rescue-uefi-boot-vm-test.nix` already proves boots end to end under
# real OVMF UEFI firmware (see that file's own header for the full provenance). One deliberate
# departure from the ISO's literal snippet: the slot is authenticated as a raw partition first, and
# the authenticated bytes are then COPIED into a tmpfs file under /run and loop-mounted from there
# (see the resolver's own RAM-copy comment), so the mount never reads the boot medium again.
#
# GENERALISED HERE from that test's single hand-built two-slot disk to any medium carrying one or
# more declared raw rescue partitions, plus an ESP carrying an optional
# `/EFI/nixrescue/current` preference file. The preference is never an authority: a UKI embeds
# `init=/nix/store/<exact-toplevel>/init` plus the squashfs byte length and SHA-256 digest. This
# resolver hashes the raw bytes before mounting them and accepts only an exact match. The pathname
# remains a coherence check after authentication; it is not mistaken for a cryptographic proof.
#
# WHAT THIS DOES NOT DECIDE: how many slots exist on any given medium, which bootloader placed a UKI
# in front of this, or how bytes got onto the medium in the first place. Those are a boot-arbitration
# module's domain and `lib.mkReconciler`'s, respectively -- see `../../modules/nixrescue.nix`'s own
# SCOPE comment. This file wires the one thing every consumer needs regardless of slot count:
# resolve which slot to mount, mount it read-only, and overlay a writable tmpfs on top before
# anything else in the boot depends on `/nix/store` existing.
#
# SYSTEMD STAGE 1, NOT SCRIPTED. The scripted (classic) initrd is deprecated and scheduled for
# removal in NixOS 26.11 -- the release this repo already tracks (`flake.nix`'s `nixpkgs` input is
# `nixos-unstable`, and at the revision this repo pins, `boot.initrd.systemd.enable` already
# defaults to `true`). This file used to do all of the below in a single
# `boot.initrd.postDeviceCommands` shell script, with the three mounts as ordinary `fileSystems.*`
# entries -- classic stage 1's implicit "run the script, then mount everything neededForBoot in
# mountpoint order" sequence. Neither half of that survives the migration as-is:
#
#   - `postDeviceCommands` has NO systemd-stage-1 equivalent at all. NixOS's own assertion for it
#     says so directly: "systemd stage 1 does not support `boot.initrd.postDeviceCommands`.
#     Instead, create systemd services using the `boot.initrd.systemd.services` options[...]".
#     The slot-resolution logic below is now `nixrescue-resolve-slot`, an ordered oneshot unit --
#     see its own comment for the precedent this shape is copied from.
#   - The three mounts below are declared directly as `boot.initrd.systemd.mounts`, not as
#     `fileSystems.*` (which NixOS would still auto-generate systemd mount units for, via its
#     `x-initrd.mount` fstab tagging -- see `nixos/modules/tasks/filesystems.nix`). Declaring them
#     as raw mount units instead means the ordering between them -- rw-store and ro-store both
#     ready before the overlay merges them -- is a real `after`/`requires` edge in the unit graph
#     that this file states explicitly, rather than something that happened to fall out of
#     whatever order a classic stage-1 script mounted `fileSystems` entries in.
#
# The UEFI VM check imports this module directly. It proves both preference and fallback using
# GPT PARTLABELs, and proves that a structurally-valid squashfs containing the wrong toplevel is
# rejected rather than selected.
#
{ config, lib, pkgs, utils, options, ... }:

let
  cfg = config.nixrescue.store;
  roStoreMount = "/sysroot/nix/.ro-store";
  rwStoreMount = "/sysroot/nix/.rw-store";
  nixStoreMount = "/sysroot/nix/store";

  # The exact same function NixOS's own generated units use to turn a `where` path into a unit
  # name (`nixos/modules/system/boot/systemd/initrd.nix`: `n = escapeSystemdPath v.where;`) --
  # computed here, not hand-typed, so a reference to "the unit backing that mount" can never drift
  # out of sync with what NixOS itself actually names it.
  roStoreUnit = "${utils.escapeSystemdPath roStoreMount}.mount";
  rwStoreUnit = "${utils.escapeSystemdPath rwStoreMount}.mount";
  nixStoreUnit = "${utils.escapeSystemdPath nixStoreMount}.mount";
in
{
  options.nixrescue.store = {
    slotDevices = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "/dev/disk/by-partlabel/nixrescue"
        "/dev/disk/by-partlabel/nixrescue-a"
        "/dev/disk/by-partlabel/nixrescue-b"
        "/dev/disk/by-partlabel/nixrescue-c"
      ];
      description = ''
        Ordered raw squashfs devices this rescue UKI may use as its lower Nix store. Missing
        devices are skipped. A device is usable only when its raw bytes match the size and SHA-256
        digest authenticated by this UKI and it contains the exact embedded init= store path plus
        a nix-path-registration database.
      '';
    };

    espDevice = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "/dev/disk/by-partlabel/ESP";
      description = ''
        Optional ESP device carrying EFI/nixrescue/current. The file is only a preference among
        content-compatible slots; it can never select a slot for a different UKI generation.
        null disables the preference file completely.
      '';
    };

    pointerFile = lib.mkOption {
      type = lib.types.str;
      default = "/EFI/nixrescue/current";
      description = "Absolute path, within espDevice, of the optional preferred PARTLABEL.";
    };

    slotSearchSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 120;
      description = ''
        How long the initrd keeps probing for a slot whose raw image matches the UKI's signed
        digest, re-scanning every two seconds. Generous on purpose: a rescue booted from a slow
        USB medium must not give up because a faster, older rescue slot was found first.
      '';
    };

    deviceWaitSeconds = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 30;
      description = ''
        Maximum initrd time to wait for at least one declared slot device before probing. This
        covers kernel/udev discovery without turning a genuinely absent rescue medium into an
        unbounded boot hang.
      '';
    };
  };

  config = {

  fileSystems."/" = {
    fsType = "tmpfs";
    device = "none";
    options = [ "mode=0755" ];
  };

  # Stage 2 otherwise bind-remounts /nix/store read-only even when stage 1 handed it a writable
  # overlay. Rescue needs the tmpfs upper layer for repairs and temporary substitutions.
  boot.nixStoreMountOpts = [ ];

  # Every service and mount below depends on the systemd initrd, so it is selected explicitly
  # while the option exists. nixpkgs REMOVED `boot.initrd.systemd.enable` (the scripted initrd is
  # gone, the systemd initrd is the only one): a definition of a removed option is an assertion
  # failure, and reading its value would force the throwing `apply`. `options` never depends on
  # `config`, and `visible` is a plain bool, so this cannot recurse. On a nixpkgs without the
  # option the definition is simply dropped, which is exactly what the removal means.
  boot.initrd.systemd.enable = lib.mkIf (options.boot.initrd.systemd.enable.visible or true) true;

  boot.initrd.availableKernelModules = [
    "squashfs"
    "loop"
    "vfat"
    "nls_cp437"
    "nls_iso8859_1"
  ];
  # These are used by the resolver itself, so "available" is insufficient: load them before its
  # mount probes. "loop" is required because the authenticated image is used through a tmpfs copy
  # (see the resolver's RAM-copy comment), not through the raw partition.
  boot.initrd.kernelModules = [ "overlay" "squashfs" "loop" "vfat" ];

  # ── slot resolution: postDeviceCommands' systemd-stage-1 replacement ────────────────────────
  #
  # Same two-sided ordering idiom nixpkgs' own ZFS initrd pool-import service uses for the
  # identical problem -- "populate a stable device node/symlink a mount unit further down depends
  # on, before that mount unit ever runs" (`nixos/modules/tasks/filesystems/zfs.nix`,
  # `createImportService`: `requiredBy`/`before` both name the mount units it backs;
  # `unitConfig.DefaultDependencies = false` plus an explicit `shutdown.target` conflict, since
  # this has to run as part of the initrd's own early graph, not through the ordinary
  # shutdown-aware chain a stage-2 service gets by default). `requiredBy` alone is not enough -- it
  # adds `Requires=` onto `roStoreUnit`, but `Requires=` does not itself imply ordering, so
  # `before` carries that half.
  boot.initrd.systemd.services.nixrescue-resolve-slot = {
    description = "nixrescue: resolve which cold-mode slot to boot from";
    unitConfig.DefaultDependencies = false;
    requiredBy = [ roStoreUnit ];
    after = [ "systemd-modules-load.service" ];
    before = [ roStoreUnit "shutdown.target" ];
    conflicts = [ "shutdown.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    # `sleep` is load-bearing for the bounded kernel-device discovery wait and is not guaranteed
    # by the minimal initrd PATH, so make the coreutils dependency explicit.
    path = [ pkgs.coreutils pkgs.util-linux pkgs.gnused ];
    # The ESP is taken from `espDevice` exactly as declared and is never searched for by label:
    # a `/dev/disk/by-label/NIXRESCUE` lookup would only re-introduce the very udev dependency the
    # PARTLABEL resolution below exists to be rid of. `blkid` and `lsblk` ARE used below, but only
    # to read a partition's own GPT name off devices this configuration already names -- and both
    # ship inside the util-linux already listed above, so the image gains nothing to carry.
    script = ''
      mkdir -p /mnt-esp /mnt-slot-probe

      # Every rejected candidate is recorded with its reason, so a boot that finds nothing can SAY
      # what it saw instead of leaving the operator with a bare FATAL line. The same file, plus the
      # decision log below, outlive switch_root under /run, where a human with the machine in front
      # of them (or an SSH session) can read what the initrd actually decided.
      rejections=/run/nixrescue-slot-rejections
      logFile=/run/nixrescue-resolve.log
      : > "$rejections"
      : > "$logFile"
      # Three destinations on purpose: the journal (what `journalctl -xb` shows from the emergency
      # shell), /run (survives switch_root, so the running rescue can still say what it did), and
      # the CONSOLE -- a human standing at a machine whose rescue found nothing must see the list of
      # candidates and their reasons without first having to know how to ask for it.
      log() {
        printf 'nixrescue: %s\n' "$*" >> "$logFile"
        printf 'nixrescue: %s\n' "$*" >&2
        printf 'nixrescue: %s\n' "$*" > /dev/console 2>/dev/null || true
      }
      log "resolving which cold-mode slot to boot from"

      # This unit is intentionally not Requires=-bound to every possible slot: missing slots are
      # legal, and one generic image lists singular plus A/B/C shapes. Kernel discovery can still
      # finish after the initrd service graph starts, so wait boundedly for ANY candidate instead
      # of making one instantaneous, permanently wrong absence decision.
      remaining=${toString cfg.deviceWaitSeconds}
      while [ "$remaining" -gt 0 ]; do
        slot_seen=""
        for candidate in ${lib.concatMapStringsSep " " lib.escapeShellArg cfg.slotDevices}; do
          if [ -e "$candidate" ]; then
            slot_seen=1
            break
          fi
        done
        [ -n "$slot_seen" ] && break
        sleep 1
        remaining=$((remaining - 1))
      done

      init_path=""
      image_sha256=""
      image_size=""
      for argument in $(cat /proc/cmdline); do
        case "$argument" in
          init=*) init_path="''${argument#init=}" ;;
          nixrescue.imageSha256=*) image_sha256="''${argument#nixrescue.imageSha256=}" ;;
          nixrescue.imageSize=*) image_size="''${argument#nixrescue.imageSize=}" ;;
        esac
      done
      case "$init_path" in
        /nix/store/*/init) ;;
        *)
          log "FATAL: UKI command line has no safe /nix/store/.../init path"
          exit 1
          ;;
      esac
      case "$init_path" in
        *".."*)
          log "FATAL: refusing unsafe init path: $init_path"
          exit 1
          ;;
      esac
      relative_init="''${init_path#/nix/store/}"
      case "$image_sha256" in
        *[!0-9a-f]*|"")
          log "FATAL: UKI command line has no safe lowercase SHA-256 image digest"
          exit 1
          ;;
      esac
      [ "''${#image_sha256}" -eq 64 ] || {
        log "FATAL: UKI image digest is not 64 hexadecimal characters"
        exit 1
      }
      case "$image_size" in
        *[!0-9]*|""|0)
          log "FATAL: UKI command line has no safe positive image size"
          exit 1
          ;;
      esac

      pointer=""
      ${lib.optionalString (cfg.espDevice != null) ''
      if [ -e ${lib.escapeShellArg cfg.espDevice} ] && mount -t vfat -o ro ${lib.escapeShellArg cfg.espDevice} /mnt-esp 2>/dev/null; then
        if [ -r /mnt-esp${lib.escapeShellArg cfg.pointerFile} ]; then
          pointer=$(cat /mnt-esp${lib.escapeShellArg cfg.pointerFile} 2>/dev/null | tr -d ' \t\r\n') || true
        fi
        umount /mnt-esp 2>/dev/null || true
      else
        log "no declared ESP found (or it would not mount) -- probing slots in order"
      fi
      ''}

      # --- the authenticated image is used through a RAM copy -----------------------------------
      #
      # The bytes that are mounted are not the bytes that were just authenticated on the medium:
      # the verified image is COPIED into a tmpfs file under the initrd's /run and re-hashed
      # there, so the digest check covers the object the kernel actually parses. That closes the
      # gap between checking and using the medium (a stick can be yanked or lie differently on a
      # second read) and it takes the boot medium out of the path entirely: the stick may be
      # pulled once the copy is in place. nixpkgs' systemd initrd rbinds the initrd's /run onto
      # /sysroot/run before switch_root (`nixos/modules/system/boot/systemd/initrd.nix`, the
      # /sysroot/run mount), so the file and the loop device attached to it survive the handoff.
      #
      # The fallback is a memory limit, nothing else: when MemAvailable cannot cover 2x the image
      # (the copy itself plus the page cache and overlay headroom a repair session needs), the
      # slot stays the lower store and the medium has to stay in. Which one was used is logged.
      ramImage=/run/nixrescue/image.squashfs
      ramLoop=""

      memAvailableKb() {
        sed -n 's/^MemAvailable:[[:space:]]*\([0-9]*\).*/\1/p' /proc/meminfo
      }
      releaseRamCopy() {
        if [ -n "$ramLoop" ]; then
          losetup -d "$ramLoop" 2>/dev/null || true
          ramLoop=""
        fi
        rm -f "$ramImage"
      }

      # Never ask the kernel's squashfs parser to touch unauthenticated rescue bytes. An attacker
      # can manufacture the signed UKI's expected store pathname inside an arbitrary filesystem;
      # only the digest embedded in that signed UKI authenticates the external image.
      #
      # $1 is the REAL block device. On success `chosen` names what the ro-store must mount: the
      # loop device over the authenticated RAM copy, or $1 itself when RAM is too small.
      trySlot() {
        slot_reason=""
        [ -b "$1" ] || { slot_reason="not a block device"; return 1; }
        device_size=$(blockdev --getsize64 "$1") || { slot_reason="its size cannot be read"; return 1; }
        if [ "$image_size" -gt "$device_size" ]; then
          slot_reason="smaller ($device_size bytes) than the signed image ($image_size bytes)"
          return 1
        fi
        actual_sha256=$(head -c "$image_size" "$1" | sha256sum | cut -d' ' -f1) || { slot_reason="its raw bytes cannot be read"; return 1; }
        if [ "$actual_sha256" != "$image_sha256" ]; then
          slot_reason="raw image digest $actual_sha256 does not match the signed UKI"
          log "rejecting $1: $slot_reason"
          return 1
        fi

        available_kb=$(memAvailableKb)
        needed_kb=$(( (image_size * 2 + 1023) / 1024 ))
        image_kb=$(( (image_size + 1023) / 1024 ))
        use="$1"
        mode="slot"
        ram_note="no RAM copy: ''${available_kb:-unknown} kB available, $needed_kb kB needed"
        if [ -n "$available_kb" ] && [ "$available_kb" -ge "$needed_kb" ]; then
          # The initrd's /run is a tmpfs whose size systemd derives from RAM, which on a modest
          # machine is smaller than a rescue image. Raise the ceiling before writing: tmpfs
          # allocates lazily, and the 2x MemAvailable test above is what guarantees the pages
          # exist. The file must live on THIS tmpfs, with no nested mount of its own -- nixpkgs
          # rbinds the initrd /run onto /sysroot/run before switch_root, and only the mounts that
          # exist at that moment travel with it.
          mount -o "remount,size=$(( (needed_kb + 1023) / 1024 ))M" /run 2>/dev/null || true
          run_avail_kb=$(df -k --output=avail /run 2>/dev/null | tail -n1 | tr -d ' ')
          if [ -n "$run_avail_kb" ] && [ "$run_avail_kb" -lt "$image_kb" ]; then
            ram_note="/run holds only $run_avail_kb kB free, the copy needs $image_kb kB"
          else
            mkdir -p /run/nixrescue
            rm -f "$ramImage"
            if head -c "$image_size" "$1" > "$ramImage"; then
              ram_sha256=$(sha256sum "$ramImage" | cut -d' ' -f1)
              if [ "$ram_sha256" != "$image_sha256" ]; then
                # The medium hashed correctly a moment ago, so the copy is what differs. Never
                # mount it, and do not fall back to the medium for bytes that could not be
                # reproduced.
                slot_reason="the RAM copy does not reproduce the signed digest"
                rm -f "$ramImage"
                return 1
              fi
              if ramLoop=$(losetup --find --show --read-only "$ramImage" 2>/dev/null); then
                use="$ramLoop"
                mode="RAM copy"
                ram_note="$available_kb kB available, $needed_kb kB needed"
              else
                ramLoop=""
                rm -f "$ramImage"
                ram_note="the copy could not be attached to a loop device"
              fi
            else
              rm -f "$ramImage"
              ram_note="the copy into /run failed (no space)"
            fi
          fi
        fi

        if ! mount -t squashfs -o ro "$use" /mnt-slot-probe; then
          slot_reason="the authenticated bytes do not mount as squashfs"
          umount /mnt-slot-probe 2>/dev/null || true
          releaseRamCopy
          return 1
        fi
        if [ ! -e "/mnt-slot-probe/$relative_init" ] || [ ! -r /mnt-slot-probe/nix-path-registration ]; then
          slot_reason="it carries no $relative_init or no nix-path-registration"
          umount /mnt-slot-probe 2>/dev/null || true
          releaseRamCopy
          return 1
        fi
        umount /mnt-slot-probe 2>/dev/null || true

        if [ "$mode" = "RAM copy" ]; then
          log "using a RAM copy of $1 at $ramImage (loop $ramLoop, $ram_note); the boot medium is no longer needed"
        else
          log "using the slot in place at $1 ($ram_note); the medium must stay in"
        fi
        # A stable, machine-readable record of WHICH byte source was authenticated and HOW it is
        # used -- the boot chain tests and the operator both read this instead of trusting a log
        # line, and it lives under /run so it survives switch_root with the copy it describes.
        printf 'device=%s\nmode=%s\nmounted=%s\n' "$1" "$mode" "$use" > /run/nixrescue-active-slot-info
        chosen="$use"
        return 0
      }

      # -- resolving the preferred PARTLABEL without ever consulting udev --------------------
      #
      # This used to read `/dev/disk/by-partlabel/$pointer` straight off the filesystem, and that
      # was a race rather than a shortcut. Everything under `/dev/disk/` is created by udev, yet
      # this unit is ordered only after `systemd-modules-load.service`, and the discovery wait
      # above is satisfied by the kernel's own devtmpfs nodes -- a `slotDevices` list of raw
      # partition nodes (which is exactly what the UEFI boot check declares) needs no udev at all,
      # so the wait returns while udev is still working. The read could therefore happen before
      # that symlink existed: the preference silently read as "absent", the resolver fell through
      # to first-available probing, and on a medium whose other slot is ALSO digest-valid it
      # mounted the wrong slot. Winning that race is not a passing test, merely a lucky one.
      #
      # `blkid -p` is a LOW-LEVEL probe. It consults neither the blkid cache nor the udev
      # database, reading the GPT entry out of the partition table itself, so it answers correctly
      # the instant the kernel has published the partition -- no ordering edge required against
      # anything that does not already gate this unit. `lsblk` is kept as a second opinion for a
      # device whose name blkid declines to report; both live in the util-linux already on this
      # unit's PATH, so neither costs the image a byte.
      #
      # Confining the search to the declared `slotDevices` is deliberate on top of that: a
      # preference may only ever choose AMONG the slots this UKI declares, never name some
      # arbitrary partition elsewhere on the machine. It also means the selector -- and so what
      # finally lands in /proc/self/mountinfo -- is the declared slot device itself rather than a
      # symlink into /dev/disk.
      partlabelOf() {
        probed=$(blkid -p -s PART_ENTRY_NAME -o value "$1" 2>/dev/null) || probed=""
        if [ -z "$probed" ]; then
          probed=$(lsblk -dn -o PARTLABEL "$1" 2>/dev/null) || probed=""
        fi
        printf '%s' "$probed" | tr -d ' \t\r\n'
      }

      slotForPartlabel() {
        for device in ${lib.concatMapStringsSep " " lib.escapeShellArg cfg.slotDevices}; do
          [ -b "$device" ] || continue
          if [ "$(partlabelOf "$device")" = "$1" ]; then
            printf '%s' "$device"
            return 0
          fi
        done
        return 1
      }

      # The wait above returns as soon as the FIRST declared slot is present, which is not at all
      # the same as every declared slot being present -- with by-partlabel `slotDevices` udev
      # publishes them one worker at a time. A preference naming a slot that is merely LATE must
      # not be mistaken for one naming a slot that is ABSENT, so spend what is left of the same
      # bounded discovery budget looking for it. A genuinely stale pointer still falls back to
      # probing at the end of that budget instead of hanging the boot.
      resolvePreferredSlot() {
        attempts=$remaining
        while :; do
          if found=$(slotForPartlabel "$1"); then
            printf '%s' "$found"
            return 0
          fi
          [ "$attempts" -gt 0 ] || return 1
          sleep 1
          attempts=$((attempts - 1))
        done
      }

      chosen=""
      if [ -n "$pointer" ]; then
        case "$pointer" in
          *[!A-Za-z0-9._-]*|"")
            log "ignoring invalid preferred PARTLABEL '$pointer'"
            ;;
          *)
            candidate=$(resolvePreferredSlot "$pointer") || candidate=""
            if [ -n "$candidate" ] && trySlot "$(readlink -f "$candidate")"; then
              log "preference names compatible slot '$pointer' at $candidate -- honoured"
            else
              log "preference '$pointer' is absent or incompatible with $init_path -- probing"
            fi
            ;;
        esac
      fi

      # Probe until a slot whose RAW DIGEST matches appears, not merely until some slot-shaped
      # name exists. On real hardware the medium we booted from is often the slowest device (a USB
      # stick enumerates seconds after an internal NVMe), and the machine may carry other rescue
      # slots with the same PARTLABEL from an older release (the Elitebook's internal `nixrescue`,
      # srv's `nixrescue-a/b/c`); a by-partlabel symlink then names only ONE of the duplicates,
      # possibly the wrong one. So every partition whose GPT name (read from the kernel's own
      # uevent, no udev involved) is a rescue slot name is a candidate -- and those come FIRST,
      # because they are the kernel's own device-level facts and they exist even while udev's
      # /dev/disk/by-partlabel links do not yet. The declared slotDevices follow as extras (a
      # consumer may point at a device whose GPT name is not a rescue name). Each is tried once per
      # (device, size) until the deadline. The digest check in trySlot stays the only thing that
      # authenticates a slot.
      rescueParts() {
        for ev in /sys/class/block/*/uevent; do
          name=$(sed -n 's/^PARTNAME=//p' "$ev" 2>/dev/null)
          case "$name" in
            nixrescue|nixrescue-[a-z]) ;;
            *) continue ;;
          esac
          dev=$(sed -n 's/^DEVNAME=//p' "$ev" 2>/dev/null)
          [ -n "$dev" ] && printf '/dev/%s\n' "$dev"
        done
      }
      rejected=" "
      deadline=$(( $(date +%s) + ${toString cfg.slotSearchSeconds} ))
      while [ -z "$chosen" ]; do
        for candidate in $(rescueParts) ${lib.concatMapStringsSep " " lib.escapeShellArg cfg.slotDevices}; do
          [ -b "$candidate" ] || continue
          real=$(readlink -f "$candidate")
          size=$(blockdev --getsize64 "$real" 2>/dev/null)
          key="$real:$size"
          case "$rejected" in *" $key "*) continue ;; esac
          if trySlot "$real"; then
            log "probing found a slot compatible with $init_path at $real ($candidate)"
            break
          fi
          rejected="$rejected$key "
          printf '%s (%s bytes, label %s): %s\n' "$real" "''${size:-?}" "$(partlabelOf "$real" || true)" "$slot_reason" >> "$rejections"
        done
        [ -n "$chosen" ] && break
        if [ "$(date +%s)" -ge "$deadline" ]; then
          break
        fi
        sleep 2
      done

      if [ -z "$chosen" ]; then
        log "FATAL: no slot matches the UKI's signed image digest and init path $init_path"
        log "every candidate probed for ${toString cfg.slotSearchSeconds}s:"
        if [ -s "$rejections" ]; then
          # The whole list, on the console too: this is the sentence a human standing at the
          # machine needs, and it must not require knowing journalctl to read it.
          sed 's/^/nixrescue:   /' "$rejections" >&2
          sed 's/^/nixrescue:   /' "$rejections" >> "$logFile"
          sed 's/^/nixrescue:   /' "$rejections" > /dev/console 2>/dev/null || true
        else
          log "  no partition named nixrescue or nixrescue-[a-z] was found at all"
        fi
        exit 1
      else
        # Keep the selector outside /dev. systemd treats any mount What= below /dev as a device
        # unit and waits for a udev event; a resolver-created symlink has no such event and would
        # deadlock for the default device timeout even though its target already exists.
        ln -sf "$chosen" /run/nixrescue-active-slot
        log "active slot -> $chosen"
      fi
    '';
  };

  # ── the overlay mounts themselves: explicit units, explicit ordering ────────────────────────
  #
  # Raw `boot.initrd.systemd.mounts` entries, not `fileSystems.*` sugar -- see this file's own
  # header for why. `where` therefore carries the literal `/sysroot` prefix: unlike `fileSystems.*`
  # (which NixOS's fstab-generator prefixes for you inside the initrd, via its `x-initrd.mount`
  # handling in `nixos/modules/tasks/filesystems.nix`), a raw mount-unit `where` is used exactly as
  # given, with no implicit rewriting.
  boot.initrd.systemd.mounts = [
    {
      # Populated by nixrescue-resolve-slot above, before this unit ever runs -- the same
      # stable-symlink-populated-by-initrd pattern LUKS/LVM device-mapper nodes already rely on.
      where = roStoreMount;
      what = "/run/nixrescue-active-slot";
      type = "squashfs";
      options = "ro";
    }
    {
      where = rwStoreMount;
      what = "tmpfs";
      type = "tmpfs";
      options = "mode=0755";
    }
    {
      where = nixStoreMount;
      what = "overlay";
      type = "overlay";
      options = "lowerdir=${roStoreMount},upperdir=${rwStoreMount}/store,workdir=${rwStoreMount}/work";
      # NOT automatic: `where` here (/sysroot/nix/store) is not a subpath of either
      # /sysroot/nix/.ro-store or /sysroot/nix/.rw-store, so systemd's own implicit
      # mount-nesting dependency (which fires when one mountpoint IS a subpath of another) never
      # applies here -- both have to be named explicitly. That explicit edge is the entire point
      # of moving this out of an implicit script sequence.
      after = [ roStoreUnit rwStoreUnit ];
      requires = [ roStoreUnit rwStoreUnit ];
      # The one unit in this file actually pulled into the boot transaction by name; ro-store and
      # rw-store above are pulled in transitively through THIS unit's own `requires` (immediately
      # above), not because either names `initrd-fs.target` itself.
      requiredBy = [ "initrd-fs.target" ];
      before = [ "initrd-fs.target" ];
    }
  ];

  # overlayfs needs its upperdir/workdir to exist before the overlay mount is attempted --
  # `/nix/.rw-store` is a fresh tmpfs, so nothing creates them on its own. Same shape as NixOS's
  # own `preMountService` (`nixos/modules/tasks/filesystems/overlayfs.nix`): a oneshot ordered
  # before the mount it prepares for, gated (via `RequiresMountsFor`) on the directory it must
  # create already being mounted.
  boot.initrd.systemd.services.nixrescue-prepare-overlay-dirs = {
    description = "nixrescue: create the overlay's upper/work directories inside the rw store";
    unitConfig = {
      DefaultDependencies = false;
      RequiresMountsFor = rwStoreMount;
    };
    requiredBy = [ nixStoreUnit ];
    before = [ nixStoreUnit "shutdown.target" ];
    conflicts = [ "shutdown.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.coreutils}/bin/mkdir -p -m 0755 ${rwStoreMount}/store ${rwStoreMount}/work";
    };
  };

  # The Nix database baked into the squashfs by the same closureInfo-driven `make-squashfs.nix`
  # every consumer of this arrangement should build the slot with (copied pattern, see this file's
  # own header) -- same oneshot-before-nix-daemon ordering `iso-image.nix` itself uses. This is a
  # STAGE 2 service (plain `systemd.services`, not `boot.initrd.systemd.services`) -- it runs after
  # switch_root, entirely unaffected by which stage-1 flavour assembled the store it registers, so
  # nothing here changed with the migration above.
  systemd.services.nixrescue-register-nix-paths = {
    description = "nixrescue: load the Nix database baked inside the squashfs";
    unitConfig.DefaultDependencies = false;
    wantedBy = [ "sysinit.target" ];
    before = [
      "sysinit.target"
      "shutdown.target"
      "nix-daemon.socket"
      "nix-daemon.service"
    ];
    after = [ "local-fs.target" ];
    conflicts = [ "shutdown.target" ];
    restartIfChanged = false;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      ${lib.getExe' config.nix.package.out "nix-store"} --load-db < /nix/store/nix-path-registration
    '';
  };

  assertions = [
    {
      assertion = cfg.slotDevices != [ ];
      message = "nixrescue.store.slotDevices must name at least one raw rescue slot.";
    }
    {
      assertion = lib.hasPrefix "/" cfg.pointerFile && !(lib.hasInfix ".." cfg.pointerFile);
      message = "nixrescue.store.pointerFile must be an absolute path without '..'.";
    }
  ];
  };
}
