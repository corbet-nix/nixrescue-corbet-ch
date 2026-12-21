# checks/rescue-media.nix
#
# Eval tests for lib/mkRescueKernel.nix, lib/mkRescueIso.nix and
# lib/mkRescueNetboot.nix, composed over obviously-fake fixture
# kernel/ZFS values (a `linux-...-fake-...` runCommand derivation and a
# `zfs-fake-...` one; the word "fake" is in every fixture name and no
# fixture carries a real fleet version). Proves:
#
#   - the kernel guards accept a matching pair at/above the minimum and
#     reject (at forced-toplevel evaluation) an older kernel, a ZFS
#     userland whose version mismatches the kernel-module package, and
#     a kernel set that provides no module package for the ZFS;
#   - the ISO config renders the neutral volumeID/baseName,
#     makeEfiBootable/makeUsbBootable, the zstd-19 squashfs ceiling,
#     `copytoram` in the kernel params and the forced 5 s timeout;
#   - the netboot config renders the injected closure module's unit,
#     keeps the zstd-19 ceiling, and builds its UKI through the
#     injected mkUki stub with the netboot ramdisk as initrd (the stub
#     records its arguments; no real ukify runs here);
#   - mkRescueNetboot refuses a null mkUki / closure module at
#     builder-call time, naming the nixboot deployer.
#
# Nothing is built beyond cheap derivations: assertion failures are
# forced the way checks/slot.nix forces them (`system.build.toplevel`
# drvPath), and the ISO/netboot configs are read, not built.
{ pkgs, nixpkgs, system, nixfsFlake, rescueSystemModule, mkRescueKernel, mkRescueIso, mkRescueNetboot }:

let
  lib = pkgs.lib;

  # An obviously-fake kernel: a runCommand derivation whose passthru
  # carries the attributes the module system reads off a real kernel
  # (`features`, `kernelAtLeast`/`kernelOlder`, and an `override` that
  # survives boot.kernelPackages' apply function). The delivery names
  # say "fake" and the versions are invented.
  mkFakeKernel =
    { version, variant ? "fake-variant" }:
    let
      kern = pkgs.runCommand "linux-cachyos-fake-${version}"
        {
          inherit version;
          passthru = {
            inherit variant;
            cachyosVariant = variant;
            features = { };
            kernelAtLeast = v: lib.versionAtLeast version v;
            kernelOlder = v: lib.versionOlder version v;
            isLTS = false;
            isZen = false;
            modDirVersion = version;
            buildDTBs = false;
            installTargetFor = lib.const "fake-install-target";
            configfile = "/fake/kernel-configfile";
            target = "fake-kernel-target";
            config = {
              isSet = _: true;
              isYes = _: true;
              isEnabled = _: true;
              isDisabled = _: false;
              isModule = _: false;
              isNo = _: false;
              getValue = _: null;
            };
            # boot.kernelPackages' apply calls kernel.override; behave
            # like a real kernel's override (new derivation, features
            # merged) without needing a compiler toolchain here.
            override = f:
              kern.overrideAttrs (old: {
                passthru = old.passthru // {
                  features = (old.passthru.features or { })
                    // ((f { }).features or { });
                };
              });
          };
        }
        ''
          mkdir -p $out
          touch $out/kernel
        '';
    in
    kern;

  # An obviously-fake ZFS package (userland or kernel module): version
  # plus the kernelModuleAttribute the kernel set is keyed by.
  mkFakeZfs =
    { version, kernelVersion, module ? false }:
    pkgs.runCommand
      (if module then "zfs-kernel-fake-${version}-${kernelVersion}" else "zfs-fake-${version}")
      {
        inherit version;
        passthru.kernelModuleAttribute = "zfs_fake";
      }
      ''
        mkdir -p $out/bin $out/sbin $out/lib/security
        touch $out/bin/zfs
      '';

  # A fake kernel package set: the real linuxPackages fixed point with
  # `kernel` (and the set-level kernelAtLeast/kernelOlder that modules
  # read off the set) replaced by the fixture, plus the fixture ZFS
  # kernel module under `zfs_fake` unless `withZfsModule` is false.
  mkFakeKernelPackages =
    { kernelVersion, zfsModuleVersion ? "2.4.4", withZfsModule ? true }:
    let
      fakeKernel = mkFakeKernel { version = kernelVersion; };
    in
    pkgs.linuxPackages.extend (self: super: {
      kernel = fakeKernel;
      inherit (fakeKernel) kernelAtLeast kernelOlder;
      zfs_fake = mkFakeZfs {
        version = zfsModuleVersion;
        kernelVersion = kernelVersion;
        module = true;
      };
    } // lib.optionalAttrs (!withZfsModule) { zfs_fake = null; });

  minKernelVersion = "6.12";

  goodKernelModule = mkRescueKernel {
    rescueKernelPackages = mkFakeKernelPackages { kernelVersion = "6.99.0"; };
    rescueZfsPackage = mkFakeZfs { version = "2.4.4"; kernelVersion = "6.99.0"; };
    inherit minKernelVersion;
  };

  oldKernelModule = mkRescueKernel {
    rescueKernelPackages = mkFakeKernelPackages { kernelVersion = "6.1.0"; };
    rescueZfsPackage = mkFakeZfs { version = "2.4.4"; kernelVersion = "6.1.0"; };
    inherit minKernelVersion;
  };

  mismatchedZfsModule = mkRescueKernel {
    rescueKernelPackages = mkFakeKernelPackages { kernelVersion = "6.99.0"; zfsModuleVersion = "2.3.0"; };
    rescueZfsPackage = mkFakeZfs { version = "2.4.4"; kernelVersion = "6.99.0"; };
    inherit minKernelVersion;
  };

  missingZfsModule = mkRescueKernel {
    rescueKernelPackages = mkFakeKernelPackages { kernelVersion = "6.99.0"; withZfsModule = false; };
    rescueZfsPackage = mkFakeZfs { version = "2.4.4"; kernelVersion = "6.99.0"; };
    inherit minKernelVersion;
  };

  minimalConfig = kernelModule:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      inherit system;
      modules = [
        kernelModule
        {
          boot.loader.grub.enable = false;
          fileSystems."/" = { device = "none"; fsType = "tmpfs"; };
          networking.hostId = "beef0001";
          system.stateVersion = "25.05";
        }
      ];
    }).config;

  # Forces NixOS assertion enforcement (see checks/slot.nix).
  evalFails = kernelModule:
    !(builtins.tryEval
      (builtins.seq (minimalConfig kernelModule).system.build.toplevel.drvPath true)).success;

  evalSucceeds = kernelModule:
    (builtins.tryEval
      (builtins.seq (minimalConfig kernelModule).system.build.toplevel.drvPath true)).success;

  goodCfg = minimalConfig goodKernelModule;

  rescueSystemValues = {
    nixrescue.system.operatorUser = "operator";
    nixrescue.system.bundle = null;
    nixrescue.system.meshPackage = null;
    nixrescue.system.curatedFirmware = null;
    nixrescue.system.adminSshKeys = [ ];
  };

  iso = mkRescueIso {
    inherit nixpkgs system rescueSystemModule;
    nixfs = nixfsFlake;
    nixfsLib = nixfsFlake.lib;
    rescueKernel = goodKernelModule;
    extraModules = [ rescueSystemValues ];
  };
  isoCfg = iso.config;

  # The injected mkUki stub: records its arguments in a plain attrset
  # instead of running ukify, so the check proves the netboot builder
  # passes the netboot ramdisk and os-release text through.
  mkUkiStub =
    { name, toplevel, initrd, osReleaseText, ... }:
    {
      inherit name initrd osReleaseText;
      toplevelName = toplevel.name or "toplevel";
      stub = "mkUkiStub";
    };

  # The injected closure module stand-in: the unit nixboot's generic
  # netboot closure module would define, in miniature.
  netbootClosureModuleStub = { lib, ... }: {
    boot.initrd.systemd.services.nixrescue-netboot-closure = {
      description = "Fixture closure discovery (stub module)";
      wantedBy = [ "initrd.target" ];
      serviceConfig.Type = "oneshot";
      script = lib.mkDefault "fixture-closure-discovery";
    };
  };

  netboot = mkRescueNetboot {
    inherit nixpkgs system rescueSystemModule;
    nixfs = nixfsFlake;
    nixfsLib = nixfsFlake.lib;
    rescueKernel = goodKernelModule;
    mkUki = mkUkiStub;
    netbootClosureModule = netbootClosureModuleStub;
    extraModules = [ rescueSystemValues ];
  };
  netbootCfg = netboot.config;
  netbootUkiArgs = netbootCfg.system.build.netbootUki;

  nullMkuKiFails =
    !(builtins.tryEval
      (mkRescueNetboot {
        inherit nixpkgs system rescueSystemModule;
        nixfs = nixfsFlake;
        nixfsLib = nixfsFlake.lib;
        rescueKernel = goodKernelModule;
        mkUki = null;
        netbootClosureModule = netbootClosureModuleStub;
      })).success;

  nullClosureFails =
    !(builtins.tryEval
      (mkRescueNetboot {
        inherit nixpkgs system rescueSystemModule;
        nixfs = nixfsFlake;
        nixfsLib = nixfsFlake.lib;
        rescueKernel = goodKernelModule;
        mkUki = mkUkiStub;
        netbootClosureModule = null;
      })).success;

  check = name: ok: detail: { inherit name ok detail; };

  results = [
    (check "matching kernel/ZFS pair above the minimum evaluates"
      (evalSucceeds goodKernelModule)
      "goodKernelModule forces to a toplevel drvPath with no assertion failure")

    (check "kernel below the minimum fails evaluation"
      (evalFails oldKernelModule)
      "a 6.1.0 fixture kernel against a 6.12 minimum must be refused")

    (check "ZFS userland mismatching the kernel module fails evaluation"
      (evalFails mismatchedZfsModule)
      "userland 2.4.4 against a 2.3.0 kernel module must be refused")

    (check "kernel set without the ZFS module package fails evaluation"
      (evalFails missingZfsModule)
      "a set with no zfs_fake package must be refused")

    (check "kernel module renders the consumer's kernel set and ZFS package"
      (goodCfg.boot.kernelPackages.kernel.version == "6.99.0"
        && goodCfg.boot.zfs.package.version == "2.4.4")
      "boot.kernelPackages/boot.zfs.package come from the arguments")

    (check "ISO renders EFI/USB bootable with the neutral volumeID and baseName"
      (isoCfg.isoImage.makeEfiBootable == true
        && isoCfg.isoImage.makeUsbBootable == true
        && isoCfg.isoImage.volumeID == "RESCUE"
        && isoCfg.image.baseName == "rescue")
      "RESCUE/rescue are the builder defaults, not fleet names")

    (check "ISO keeps the zstd-19 squashfs ceiling and forced timeout"
      (isoCfg.isoImage.squashfsCompression == "zstd -Xcompression-level 19"
        && isoCfg.boot.loader.timeout == 5)
      "squashfsCompression and boot.loader.timeout are forced by the builder")

    (check "ISO carries copytoram in its kernel params"
      (lib.elem "copytoram" isoCfg.boot.kernelParams)
      "the default boot entry copies the store to RAM")

    (check "netboot renders the injected closure module unit"
      (netbootCfg.boot.initrd.systemd.services ? nixrescue-netboot-closure)
      "the closure unit comes from the netbootClosureModule argument")

    (check "netboot keeps the zstd-19 squashfs ceiling"
      (netbootCfg.netboot.squashfsCompression == "zstd -Xcompression-level 19")
      "netboot.squashfsCompression is the ceiling, not a weaker default")

    (check "netboot UKI is built via the injected mkUki with the netboot ramdisk"
      (netbootUkiArgs.stub == "mkUkiStub"
        && lib.hasSuffix "/initrd" netbootUkiArgs.initrd
        && netbootUkiArgs.initrd == "${netbootCfg.system.build.netbootRamdisk}/initrd"
        && lib.hasInfix "ID=nixrescue" netbootUkiArgs.osReleaseText)
      "the stub recorded the netboot ramdisk path and the os-release text")

    (check "mkRescueNetboot refuses a null mkUki"
      nullMkuKiFails
      "mkUki is a required argument naming the nixboot deployer")

    (check "mkRescueNetboot refuses a null closure module"
      nullClosureFails
      "netbootClosureModule is a required argument naming the nixboot deployer")
  ];

  allResults = results;
  failed = builtins.filter (r: !r.ok) allResults;
  report = lib.concatMapStringsSep "\n" (r: "  - ${r.name}: ${r.detail}") failed;
in
if failed != [ ]
then
  throw ''
    nixrescue rescue-media check FAILED (${toString (builtins.length failed)}/${toString (builtins.length allResults)}):
    ${report}
  ''
else
  pkgs.runCommand "nixrescue-rescue-media"
  {
    passedCount = toString (builtins.length allResults);
  }
    ''
      set -eu
      echo "all $passedCount nixrescue rescue-media tests passed"
      touch $out
    ''
