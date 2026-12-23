# nixrescue.crashRecorder: keep the kernel's last messages when a machine panics.
#
# This one belongs to the MAIN system, not to the rescue: import it where the kernel that may panic runs.
#
# A part of the memory is reserved at boot (crashkernel=). Early in the boot a reserve kernel, the SAME image as
# the running one, is loaded there with a small initrd of its own. A panic (also an oops with panic_on_oops and a
# hard lockup with hardlockup_panic) starts it instead of the dead kernel. It reads the old kernel's messages,
# and ONLY those, prints them to the serial console, writes them to crash/<date>.txt on the boot filesystem and
# restarts the machine (crash-recorder-init.sh).
#
# The memory image holds the disk keys and the boot filesystem is not encrypted: nothing of it but the messages
# is ever written, and the reserve system has no shell, no network and no way to unlock anything. The buffer the
# messages are read from may itself be damaged; the reader is patched to print nothing it cannot vouch for
# (crash-recorder-vmcore-dmesg.patch).
#
# With a reserve kernel loaded, a panic starts it BEFORE the pstore back ends run (kernel/panic.c), so
# efi_pstore gets nothing from a panic unless crash_kexec_post_notifiers is set.
#
# Not boot.crashDump of nixpkgs: its reserve kernel boots the whole system's initrd (which may wait for a
# passphrase), and it sets softlockup_panic=1 on the running system.
{ config, lib, pkgs, ... }:
let
  cfg = config.nixrescue.crashRecorder;

  # The reserve system loads no more than the way to the boot filesystem: a SATA or a USB disk with vfat.
  modules = pkgs.makeModulesClosure {
    rootModules = [ "sd_mod" "ahci" "xhci_pci" "ehci_pci" "usb_storage" "uas" "vfat" "nls_cp437" "nls_iso8859_1" ];
    kernel = config.system.modulesTree;
    firmware = pkgs.runCommand "no-firmware" { } "mkdir -p $out/lib/firmware";
  };

  init = pkgs.writeTextFile {
    name = "crash-recorder-init";
    executable = true;
    text = builtins.replaceStrings [ "@serial@" "@keep@" ] [ "/dev/${cfg.serialPort}" (toString cfg.keep) ]
      (builtins.readFile ./crash-recorder-init.sh);
  };

  reader = import ../lib/crashRecorderReader.nix pkgs;

  # Newer nixpkgs have an argument `symlinks` here, which callPackage would fill with the package of that name;
  # older ones refuse an argument they do not have.
  initrdArgs = lib.functionArgs (import (pkgs.path + "/pkgs/build-support/kernel/make-initrd-ng.nix"));

  initrd = pkgs.makeInitrdNG (lib.optionalAttrs (initrdArgs ? symlinks) { symlinks = { }; } // {
    name = "crash-recorder-initrd";
    compressor = "zstd";
    contents = [
      { source = "${init}"; target = "/init"; }
      { source = "${pkgs.busybox}/bin/busybox"; target = "/bin/busybox"; }
      { source = "${reader}/bin/vmcore-dmesg"; target = "/bin/vmcore-dmesg"; }
      { source = "${pkgs.kmod}/bin/kmod"; target = "/bin/modprobe"; }
      { source = "${modules}/lib/modules"; target = "/lib/modules"; }
    ];
  });

  # The reserve kernel treats the devices' address translation as the running system does: they are still set up
  # the way that system left them.
  iommuParams = lib.filter (p: builtins.match "(iommu|intel_iommu|amd_iommu)(\\..*)?=.*" p != null)
    config.boot.kernelParams;

  commandLine = lib.concatStringsSep " " ([
    "console=tty0"
    "console=${cfg.serialPort},${toString cfg.serialSpeed}"
    "nr_cpus=1"
    "reset_devices"
    "irqpoll"
  ] ++ iommuParams ++ [
    # a driver that holds the only processor would also stop the time limits of the script
    "nmi_watchdog=panic"
    "softlockup_panic=1"
    # the reserve system itself must never stand still
    "panic=10"
    "oops=panic"
  ]);
in
{
  # Apart from `enable` and the device of /boot no option has a default: each is a fact of the machine or a
  # choice its owner makes.
  options.nixrescue.crashRecorder = {
    enable = lib.mkEnableOption "the reserve kernel that saves the kernel messages after a panic";
    reservedMemory = lib.mkOption {
      type = lib.types.str;
      example = "512M";
      description = "Memory reserved at boot for the reserve kernel, as crashkernel= takes it.";
    };
    serialPort = lib.mkOption {
      type = lib.types.strMatching "tty[A-Za-z]*[0-9]+";
      example = "ttyS0";
      description = "Serial port the messages are printed to.";
    };
    serialSpeed = lib.mkOption {
      type = lib.types.ints.positive;
      example = 115200;
      description = "Speed of the serial port in baud.";
    };
    bootDevice = lib.mkOption {
      type = lib.types.str;
      default = config.fileSystems."/boot".device;
      defaultText = lib.literalExpression ''config.fileSystems."/boot".device'';
      description = "Block device of the vfat filesystem the messages are written to. Its filesystem UUID is read when the reserve kernel is loaded.";
    };
    keep = lib.mkOption {
      type = lib.types.ints.positive;
      example = 5;
      description = "How many crash/<date>.txt files stay on that filesystem.";
    };
  };

  config = lib.mkIf cfg.enable {
    boot.kernelParams = [ "crashkernel=${cfg.reservedMemory}" ];

    # Kernel and initrd are taken from the BOOTED system: after a live switch the running kernel is the old
    # one, and the modules in the initrd have to fit it.
    system.systemBuilderCommands = "ln -s ${initrd}/initrd $out/crash-recorder-initrd";
    system.build.crashRecorderInitrd = initrd;

    systemd.services.crash-recorder = {
      description = "Load the reserve kernel that records the messages of a panic";
      # Early, so that a panic during the start of the services is recorded too.
      wantedBy = [ "sysinit.target" ];
      after = [ "systemd-udevd.service" ];
      before = [ "sysinit.target" "shutdown.target" ];
      conflicts = [ "shutdown.target" ];
      # Loaded once per boot: a switch has nothing to change in it.
      restartIfChanged = false;
      unitConfig = {
        DefaultDependencies = false;
        # A system that has not been booted with the reservation yet has nothing to load into.
        ConditionKernelCommandLine = "crashkernel";
      };
      path = [ pkgs.kexec-tools pkgs.util-linux config.systemd.package ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        TimeoutStartSec = 60;
      };
      script = ''
        uuid=
        if udevadm wait --timeout=20 ${lib.escapeShellArg cfg.bootDevice}; then
          uuid=$(blkid -p -s UUID -o value ${lib.escapeShellArg cfg.bootDevice}) || uuid=
        fi
        kexec -s -p /run/booted-system/kernel --initrd=/run/booted-system/crash-recorder-initrd \
          --command-line="${commandLine}''${uuid:+ crashrec.uuid=$uuid}"
        [ "$(cat /sys/kernel/kexec_crash_loaded)" = 1 ]
        if [ -z "$uuid" ]; then
          echo "armed for the serial line only: no filesystem UUID on ${cfg.bootDevice}" >&2
          exit 1
        fi
        echo "armed: $(cat /sys/kernel/kexec_crash_size) bytes reserved, boot filesystem $uuid"
      '';
    };
  };
}
