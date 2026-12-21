# lib/mkSlotRescue.nix
# SPDX-License-Identifier: MIT
#
# The generic slot wrapper: `mkSlotRescue` composes the medium-agnostic
# rescue system (`modules/rescue-system.nix`, exported as
# `nixosModules.rescueSystem`) and the self-test module
# (`modules/selftest.nix`) with the slot-only overrides a rescue booted from
# an authenticated squashfs slot needs:
#
#   - `nixrescue.authorizedKeys`, `nixrescue.ssh.enable` and
#     `nixrescue.ssh.tpm2Credential` are forced from the arguments, so a
#     generic example's empty-key, sshd-off defaults cannot shadow a real
#     consumer's values. Enabling ssh is asserted at wrapper-call time to
#     require at least one key: because the forced list is a fixed value,
#     the runtime module's own assertion would otherwise reject a neutral
#     example whose consumer opts into sshd with no key yet. The same
#     administrator keys are also installed for
#     the operator account through `nixrescue.system.adminSshKeys` (the
#     rescue system keeps root's keys empty and locked), plus any
#     `extraAdminKeys` -- a test-only addition, empty by default.
#   - `nixrescue.selftest.wifi` is enabled from the arguments; the SSID is
#     required whenever the WiFi self-test is enabled (there is no default
#     SSID anywhere in this repository).
#   - `nixrescue.gui.package` is forced to `null`: a slot image is a text
#     console (the vault prompt, the login and every log line are on tty1),
#     so a compositor is dead weight against the slot-size budget.
#   - `nixrescue-esp-profiles` imports NetworkManager profiles written onto
#     the stick's own ESP (FAT label `stickLabel`, default `NIXRESCUE`)
#     into NetworkManager's volatile profile directory. Only that label is
#     ever read -- never an internal disk's ESP.
#   - `nixrescue-unlock` carries a `ConditionKernelCommandLine` guard so
#     the unattended self-test boot (kernel option `nixrescue.selftest`)
#     never prompts for a passphrase: it proves the boot path with no human
#     present, and the next boot is the normal system.
#   - Thunderbolt authorisation (`nixrescue-tb-authorize`, from the rescue
#     system) is ordered before the slot resolver
#     (`nixrescue-resolve-slot.service`, from `modules/overlay-store.nix`),
#     so a stick behind a Thunderbolt/USB4 dock appears before the resolver
#     looks for it.
#   - `nixrescue-diag` is the failed-resolution diagnosis unit, wired as
#     `OnFailure` of the resolver: it writes a full diagnosis to every
#     writable FAT partition carrying the stick label and to the console.
#     It reports devices and labels only -- no hostnames, no addresses.
#
# Every fleet fact is an argument: `adminSshKeys`, `bundle`, `meshPackage`,
# `extraMeshNodes`, `curatedFirmware`, `extraAdminKeys` (test-only) and
# `wifiSsid`. `bundle = null` is accepted and disables the bundle install
# (no vault session, exactly as in `modules/rescue-system.nix`); likewise
# `meshPackage = null`. The wrapper imports the rescue-system and self-test
# modules itself; a consumer composes it alongside `nixosModules.nixrescue`
# and `nixosModules.overlayStore`, as the generic example in
# `examples/rescue/configuration.nix` does. The fleet deployment wrapper
# (sops bundle paths, per-slot sizing, VM gates) stays with the consumer.
{ adminSshKeys
, bundle
, meshPackage
, curatedFirmware
, operatorUser
, extraMeshNodes ? { }
, extraAdminKeys ? [ ]
, wifiSsid ? null
, wifiEnable ? true
, sshEnable ? true
, sshTpm2Credential ? false
, stickLabel ? "NIXRESCUE"
, selftestKernelOption ? "nixrescue.selftest"
, meshNodes ? { }
, meshRoutes ? [ ]
, meshListeners ? [ ]
, vaultDevice ? null
, vaultMount ? null
, vaultTimeoutSec ? null
, passphraseKeyTimeoutSec ? null
, consoleKeyMap ? null
, supportedLocales ? null
}:

assert wifiEnable -> (wifiSsid != null && wifiSsid != "");
assert !sshEnable || adminSshKeys != [ ] || extraAdminKeys != [ ];
assert builtins.match "[A-Za-z0-9_-]+" stickLabel != null;

{ config, lib, pkgs, ... }:

let
  allAdminKeys = adminSshKeys ++ extraAdminKeys;

  # Optional rescue-system pass-throughs: only set an option when the
  # consumer supplied a value, so the rescue system's own defaults stand.
  systemPassthrough =
    lib.optionalAttrs (vaultDevice != null) { inherit vaultDevice; }
    // lib.optionalAttrs (vaultMount != null) { inherit vaultMount; }
    // lib.optionalAttrs (vaultTimeoutSec != null) { inherit vaultTimeoutSec; }
    // lib.optionalAttrs (passphraseKeyTimeoutSec != null) { inherit passphraseKeyTimeoutSec; }
    // lib.optionalAttrs (consoleKeyMap != null) { inherit consoleKeyMap; }
    // lib.optionalAttrs (supportedLocales != null) { inherit supportedLocales; };

  # `kernelOption` lives on `nixrescue.selftest` itself, not under `wifi`.
  wifiAttrs =
    { enable = wifiEnable; }
    // lib.optionalAttrs (wifiSsid != null) { ssid = wifiSsid; };
in
{
  imports = [
    ../modules/rescue-system.nix
    ../modules/selftest.nix
  ];

  nixrescue = {
    enable = lib.mkDefault true;

    # mkForce: a generic example composed underneath may state an empty key
    # list and ssh.enable = false at normal priority.
    authorizedKeys = lib.mkForce allAdminKeys;
    ssh = {
      enable = lib.mkForce sshEnable;
      tpm2Credential = lib.mkForce sshTpm2Credential;
    };

    # A slot image is headless: the text console is the interface.
    gui.package = lib.mkForce null;

    selftest = {
      kernelOption = selftestKernelOption;
      wifi = wifiAttrs;
    };

    system = {
      inherit operatorUser bundle meshPackage curatedFirmware;
      adminSshKeys = allAdminKeys;
      inherit extraMeshNodes meshNodes meshRoutes meshListeners;
    } // systemPassthrough;
  };

  # --- NetworkManager profiles written onto the stick's own ESP at stick-write time ------------
  # Plaintext WiFi profiles can sit in <ESP>/rescue/nm/*.nmconnection of the STICK (FAT label
  # given by `stickLabel`, default NIXRESCUE, set by lib/mkUsbImage.nix; never an internal
  # disk's ESP). They are copied, mode 0600, into NetworkManager's volatile profile directory:
  # the rescue connects even when the vault's age key does not match the bundle. Nothing of
  # this is in the image or the store.
  systemd.services.nixrescue-esp-profiles = {
    description = "Import NetworkManager profiles from the rescue stick's ESP";
    wantedBy = [ "multi-user.target" ];
    before = [ "NetworkManager.service" ];
    after = [ "systemd-udev-settle.service" ];
    path = [ pkgs.coreutils pkgs.util-linux pkgs.findutils ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
    script = ''
      dev=/dev/disk/by-label/${stickLabel}
      udevadm settle --timeout=20 || true
      [ -e "$dev" ] || { echo "nixrescue-esp-profiles: no ${stickLabel} stick ESP, nothing to import"; exit 0; }
      m=$(mktemp -d /run/nixrescue-esp.XXXXXX)
      mount -o ro,nosuid,nodev,noexec "$dev" "$m" || { rmdir "$m"; exit 0; }
      n=0
      install -d -m 0700 /run/NetworkManager/system-connections
      for f in "$m"/rescue/nm/*.nmconnection; do
        [ -f "$f" ] || continue
        install -m 0600 "$f" "/run/NetworkManager/system-connections/stick-$(basename "$f")"
        n=$((n + 1))
      done
      umount "$m"; rmdir "$m"
      echo "nixrescue-esp-profiles: imported $n profile(s) from the stick"
    '';
  };

  # The automatic self-test (kernel option nixrescue.selftest) must never ask for a passphrase:
  # it proves the boot path with no human present. The next boot is the normal system. Gated on
  # a bundle being composed: without one there is no unlock unit at all (see the rescue
  # system's `vaultEnabled`), and defining the condition unconditionally would render a
  # unit the rescue never asked for.
  systemd.services.nixrescue-unlock = lib.mkIf (bundle != null) {
    unitConfig.ConditionKernelCommandLine = "!${selftestKernelOption}";
  };

  # --- the stick has to appear before the slot resolver looks for it -----------------------------
  # The rescue system authorises Thunderbolt/USB4 devices so storage behind them appears;
  # here it must finish before the resolver (`nixrescue-resolve-slot.service`, from
  # modules/overlay-store.nix, which a consumer composes alongside this wrapper) starts.
  boot.initrd.systemd.services.nixrescue-tb-authorize.before = [ "nixrescue-resolve-slot.service" ];

  # On a failed slot resolution: write a full diagnosis to every writable FAT partition
  # labelled with the stick label (the stick's own ESP: pull the stick, plug it into another
  # machine, and the evidence is there) and to the console, then the emergency shell. The
  # report names devices and labels only -- no hostnames, no addresses.
  boot.initrd.systemd.services.nixrescue-resolve-slot.unitConfig.OnFailure = [ "nixrescue-diag.service" ];
  boot.initrd.systemd.services.nixrescue-diag = {
    description = "nixrescue: write the boot diagnosis to the stick and the console";
    unitConfig.DefaultDependencies = false;
    serviceConfig = { Type = "oneshot"; StandardOutput = "journal+console"; };
    # No util-linux package in `path`: the initrd's own util-linux (and extraBin) provides lsblk/blkid/dmesg.
    path = [ pkgs.coreutils pkgs.gnugrep pkgs.usbutils ];
    script = ''
      out=/run/nixrescue-diag.txt
      {
        echo "=== nixrescue diagnosis $(date -u +%FT%TZ)"
        echo "--- cmdline"; cat /proc/cmdline
        echo "--- block devices (kernel view)"
        for ev in /sys/class/block/*/uevent; do
          d=$(dirname "$ev"); echo "$(basename "$d") size=$(cat "$d/size" 2>/dev/null) removable=$(cat "$d/removable" 2>/dev/null) $(grep -E '^PARTNAME=' "$ev")"
        done
        echo "--- lsblk"; lsblk -o NAME,SIZE,TRAN,MODEL,PARTLABEL,LABEL,FSTYPE 2>&1
        echo "--- usb"; lsusb 2>&1
        echo "--- thunderbolt"; for d in /sys/bus/thunderbolt/devices/*; do echo "$d authorized=$(cat "$d/authorized" 2>/dev/null) $(cat "$d/device_name" 2>/dev/null)"; done
        echo "--- modules"; cut -d' ' -f1 /proc/modules | sort | tr '\n' ' '; echo
        echo "--- memory"; grep -E 'MemTotal|MemAvailable' /proc/meminfo
        echo "--- resolver log"; cat /run/nixrescue-resolve.log 2>&1 | tail -120
        echo "--- resolver rejections"; cat /run/nixrescue-slot-rejections 2>&1
        echo "--- resolver slot info"; cat /run/nixrescue-active-slot-info 2>&1
        echo "--- mounts"; cat /proc/mounts
        echo "--- resolver unit"; /bin/systemctl status --no-pager -l nixrescue-resolve-slot.service 2>&1 | tail -40
        echo "--- resolver journal"; /bin/journalctl -b -u nixrescue-resolve-slot.service --no-pager -o cat 2>&1 | tail -80
        echo "--- kernel messages (usb/storage/thunderbolt/errors)"; dmesg 2>&1 | grep -i -E 'usb|xhci|scsi|sd[a-z]|thunderbolt|typec|error|fail' | tail -120
      } > "$out" 2>&1
      cat "$out" > /dev/console
      mkdir -p /mnt-diag
      for ev in /sys/class/block/*/uevent; do
        dev=/dev/$(basename "$(dirname "$ev")")
        [ "$(blkid -o value -s LABEL "$dev" 2>/dev/null)" = ${stickLabel} ] || continue
        if mount -t vfat -o rw "$dev" /mnt-diag 2>/dev/null; then
          mkdir -p /mnt-diag/rescue/diag && cp "$out" "/mnt-diag/rescue/diag/boot-$(date -u +%Y%m%dT%H%M%SZ).txt" && sync
          echo "nixrescue: diagnosis written to $dev:/rescue/diag/" > /dev/console
          umount /mnt-diag
        fi
      done
      true
    '';
  };
}
