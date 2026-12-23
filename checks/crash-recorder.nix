# Eval tests of modules/crash-recorder.nix: switched off, the module changes nothing in the system; switched on,
# it reserves the memory, adds the unit and links the reserve initrd, and it demands the machine's facts.
{ pkgs, nixpkgs, crashRecorderModule }:

let
  lib = pkgs.lib;

  evalFor = modules:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      system = "x86_64-linux";
      modules = modules ++ [
        {
          boot.loader.grub.enable = false;
          boot.kernelParams = [ "iommu=pt" ];
          fileSystems."/" = { device = "none"; fsType = "tmpfs"; };
          fileSystems."/boot" = { device = "/dev/disk/by-label/BOOT"; fsType = "vfat"; };
          system.stateVersion = "25.05";
        }
      ];
    }).config;

  facts = {
    reservedMemory = "512M";
    serialPort = "ttyS0";
    serialSpeed = 115200;
    keep = 5;
  };

  without = evalFor [ ];
  off = evalFor [ crashRecorderModule ];
  on = evalFor [ crashRecorderModule { nixrescue.crashRecorder = facts // { enable = true; }; } ];
  unit = on.systemd.services.crash-recorder;

  fails = cfg: !(builtins.tryEval (builtins.seq cfg.system.build.toplevel.drvPath true)).success;

  checks = {
    "switched off, the system is the same as without the module" =
      off.system.build.toplevel.drvPath == without.system.build.toplevel.drvPath;
    "switched on, the memory is reserved" = lib.elem "crashkernel=512M" on.boot.kernelParams;
    "the reserve kernel gets the port and the address translation" =
      lib.all (p: lib.hasInfix p unit.script) [ "console=ttyS0,115200" "iommu=pt" ];
    "the messages go to the filesystem of /boot unless stated otherwise" =
      lib.hasInfix "/dev/disk/by-label/BOOT" unit.script;
    "the reserve initrd is part of the system" =
      lib.hasInfix "crash-recorder-initrd" on.system.systemBuilderCommands;
    "a machine that does not state its serial port is refused" =
      fails (evalFor [ crashRecorderModule { nixrescue.crashRecorder = removeAttrs facts [ "serialPort" ] // { enable = true; }; } ]);
  };

  failed = lib.attrNames (lib.filterAttrs (_: ok: !ok) checks);
in
if failed != [ ] then
  throw "crash-recorder: ${lib.concatStringsSep "; " failed}"
else
  pkgs.runCommand "nixrescue-crash-recorder-eval" { } "echo ${toString (lib.length (lib.attrNames checks))} > $out"
