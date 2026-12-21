# checks/slot.nix
#
# Eval/build tests for lib/mkSlotRescue.nix (the generic slot wrapper) on a
# minimal consumer configuration: operator `operator`, one fake admin key,
# a fixture bundle, no mesh package, the self-test WiFi SSID from its
# argument -- plus a second configuration proving `bundle = null` composes
# (no bundle install, no unlock unit) and the WiFi self-test SSID is
# required when enabled. Everything here is consumer-supplied; the wrapper
# must render the slot-only overrides from those values alone.
#
# The GUI forcing is proven by composing a consumer-level
# `nixrescue.gui.package` at normal priority underneath the wrapper: the
# wrapper's forced `null` must still win, so no compositor package or
# launcher appears in the composed system.
{ pkgs, nixpkgs, mkSlotRescue, nixrescueModule, overlayStoreModule }:

let
  lib = pkgs.lib;

  # A fake admin key, assembled from pieces (see RULES.md: test data that
  # looks like a key is never one literal on a source line).
  fixtureKey =
    "ssh-ed25519 "
    + "AAAA"
    + "fixturekey"
    + " operator@fixture";

  fixtureBundle = pkgs.writeText "nixrescue-test-bundle.sops.yaml" "{}\n";

  guiStandIn = pkgs.writeShellApplication {
    name = "nixrescue-test-session";
    text = ''echo "nixrescue-test-session: slot wrapper must force this out"'';
  };

  slotWrapper = mkSlotRescue {
    adminSshKeys = [ fixtureKey ];
    bundle = fixtureBundle;
    meshPackage = null;
    curatedFirmware = null;
    operatorUser = "operator";
    wifiSsid = "FixtureNet";
  };

  evalFor = extraConfig:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      system = "x86_64-linux";
      modules = [
        nixrescueModule
        overlayStoreModule
        slotWrapper
        extraConfig
        {
          boot.loader.grub.enable = false;
          fileSystems."/" = { device = "none"; fsType = "tmpfs"; };
          system.stateVersion = "25.05";
        }
      ];
    }).config;

  # Forces NixOS's own real assertion enforcement (system.build.toplevel is
  # where `lib.asserts.checkAssertWarn` actually throws), same technique
  # eval-tests.nix and rescue-system.nix use.
  evalFailsBuild = extraConfig:
    !(builtins.tryEval (builtins.seq (evalFor extraConfig).system.build.toplevel.drvPath true)).success;

  check = name: ok: detail: { inherit name ok detail; };

  cfg = evalFor { nixrescue.gui.package = guiStandIn; };

  slotWrapperNoBundle = mkSlotRescue {
    adminSshKeys = [ fixtureKey ];
    bundle = null;
    meshPackage = null;
    curatedFirmware = null;
    operatorUser = "operator";
    wifiEnable = false;
  };

  evalNoBundle = wrapper:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      system = "x86_64-linux";
      modules = [
        nixrescueModule
        overlayStoreModule
        wrapper
        {
          boot.loader.grub.enable = false;
          fileSystems."/" = { device = "none"; fsType = "tmpfs"; };
          system.stateVersion = "25.05";
        }
      ];
    }).config;

  cfgNoBundle = evalNoBundle slotWrapperNoBundle;

  # A wrapper with the WiFi self-test enabled but no SSID argument cannot be
  # built at all: mkSlotRescue asserts before the module is ever composed.
  wifiWithoutSsidFails =
    !(builtins.tryEval
      (mkSlotRescue {
        adminSshKeys = [ fixtureKey ];
        bundle = fixtureBundle;
        meshPackage = null;
        curatedFirmware = null;
        operatorUser = "operator";
      })).success;

  pkgNamed = config: name:
    lib.findFirst (p: (p.pname or p.name or "") == name) null config.environment.systemPackages;

  results = [
    (check "authorizedKeys and sshd are forced from the arguments"
      (cfg.nixrescue.authorizedKeys == [ fixtureKey ]
        && cfg.nixrescue.ssh.enable == true
        && cfg.nixrescue.ssh.tpm2Credential == false
        && cfg.nixrescue.system.adminSshKeys == [ fixtureKey ]
        && cfg.users.users.operator.openssh.authorizedKeys.keys == [ fixtureKey ])
      "the consumer's keys land on both nixrescue.authorizedKeys and the operator (root stays empty)")

    # The wrapper's forced ssh values must beat a consumer's opposite
    # setting composed underneath, tpm2Credential included (mkForce).
    (check "ssh.tpm2Credential is forced from the argument"
      ((evalFor {
        nixrescue.ssh.tpm2Credential = true;
        nixrescue.ssh.enable = false;
      }).nixrescue.ssh.tpm2Credential == false
      && (evalFor {
        nixrescue.ssh.tpm2Credential = true;
        nixrescue.ssh.enable = false;
      }).nixrescue.ssh.enable == true)
      "a consumer tpm2Credential/enable underneath cannot shadow the wrapper's forced values")

    (check "gui.package is forced to null for a headless slot image"
      (cfg.nixrescue.gui.package == null
        && pkgNamed cfg "nixrescue-test-session" == null
        && pkgNamed cfg "nixrescue-launch-gui" == null)
      "a consumer GUI package composed underneath must not survive the wrapper")

    (check "self-test WiFi is enabled from the SSID argument"
      (cfg.nixrescue.selftest.wifi.enable == true
        && cfg.nixrescue.selftest.wifi.ssid == "FixtureNet")
      "the SSID comes from wifiSsid, never from a built-in default")

    (check "ESP-profile import unit names the stick label"
      (cfg.systemd.services ? nixrescue-esp-profiles
        && lib.hasInfix "/dev/disk/by-label/NIXRESCUE"
        (cfg.systemd.services.nixrescue-esp-profiles.script or ""))
      "nixrescue-esp-profiles reads only the NIXRESCUE stick ESP")

    (check "the self-test boot never prompts for a passphrase"
      ((cfg.systemd.services.nixrescue-unlock.unitConfig.ConditionKernelCommandLine or "") == "!nixrescue.selftest")
      "nixrescue-unlock is skipped on a nixrescue.selftest boot")

    (check "Thunderbolt authorisation is ordered before the slot resolver"
      (lib.elem "nixrescue-resolve-slot.service"
        (cfg.boot.initrd.systemd.services.nixrescue-tb-authorize.before or [ ]))
      "nixrescue-tb-authorize finishes before nixrescue-resolve-slot starts")

    (check "failed resolution wires the diagnosis unit as OnFailure"
      (lib.elem "nixrescue-diag.service"
        (cfg.boot.initrd.systemd.services.nixrescue-resolve-slot.unitConfig.OnFailure or [ ])
      && cfg.boot.initrd.systemd.services ? nixrescue-diag)
      "nixrescue-resolve-slot failure runs nixrescue-diag")

    (check "diagnosis unit reports devices and labels only"
      (
        let s = cfg.boot.initrd.systemd.services.nixrescue-diag.script or "";
        in lib.hasInfix "NIXRESCUE" s
          && lib.hasInfix "/rescue/diag/" s
          && !(lib.hasInfix "FixtureNet" s)
      )
      "the diagnosis targets the stick label and names no consumer network")

    (check "bundle = null composes with no bundle install and no unlock unit"
      (!(cfgNoBundle.systemd.services ? nixrescue-unlock)
        && !(cfgNoBundle.environment.etc ? "nixrescue/bundle.sops.yaml"))
      "no vault session is composed without a bundle")

    (check "enabling the WiFi self-test without an SSID fails"
      wifiWithoutSsidFails
      "wifiSsid is required whenever the WiFi self-test is enabled")
  ];

  allResults = results;
  failed = builtins.filter (r: !r.ok) allResults;
  report = lib.concatMapStringsSep "\n" (r: "  - ${r.name}: ${r.detail}") failed;
in
if failed != [ ]
then
  throw ''
    nixrescue slot check FAILED (${toString (builtins.length failed)}/${toString (builtins.length allResults)}):
    ${report}
  ''
else
  pkgs.runCommand "nixrescue-slot"
  {
    passedCount = toString (builtins.length allResults);
  }
    ''
      set -eu
      echo "all $passedCount nixrescue slot tests passed"
      touch $out
    ''
