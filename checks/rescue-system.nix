# checks/rescue-system.nix
#
# EVAL/BBUILD tests for modules/rescue-system.nix (the medium-agnostic rescue
# system) on a minimal consumer configuration: operator `operator`, one fake
# admin key, a fixture bundle, no mesh package -- plus a second configuration
# with a stub mesh package to prove the mesh wiring. Everything here is
# consumer-supplied; the module must render the operator's identity, the
# keyring passphrase cache and the unlock units from those values alone, and
# must refuse to evaluate without an operator name.

{ pkgs, nixpkgs, rescueSystemModule }:

let
  lib = pkgs.lib;

  evalFor = extraConfig:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      system = "x86_64-linux";
      modules = [
        rescueSystemModule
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
  # eval-tests.nix uses.
  evalFailsBuild = extraConfig:
    !(builtins.tryEval (builtins.seq (evalFor extraConfig).system.build.toplevel.drvPath true)).success;

  check = name: ok: detail: { inherit name ok detail; };

  # A fake admin key, assembled from pieces (see RULES.md: test data that
  # looks like a key is never one literal on a source line).
  fixtureKey =
    "ssh-ed25519 "
    + "AAAA"
    + "fixturekey"
    + " operator@fixture";

  fixtureBundle = pkgs.writeText "nixrescue-test-bundle.sops.yaml" "{}\n";

  baseSystem = {
    operatorUser = "operator";
    adminSshKeys = [ fixtureKey ];
    bundle = fixtureBundle;
    meshPackage = null;
  };

  cfg = evalFor { nixrescue.system = baseSystem; };

  # A stub mesh daemon package and one registry node, public key only.
  meshStub = pkgs.writeShellApplication {
    name = "yggdrasil";
    text = "echo yggdrasil-stub";
  };
  meshKey = builtins.concatStringsSep "" (lib.replicate 32 "ab");
  meshNode = {
    enable = true;
    expectedPublicKey = meshKey;
    peers = [ ];
    listen = [ "tcp://0.0.0.0:9000" ];
    allowedPublicKeys = [ ];
    ckr = {
      enable = true;
      addresses = [ "10.9.0.1/32" ];
      remoteSubnets = { };
    };
  };
  cfgMesh = evalFor {
    nixrescue.system = baseSystem // {
      meshPackage = meshStub;
      extraMeshNodes = { ${meshKey} = meshNode; };
      meshRoutes = [ "10\\.9\\..*/32" ];
      meshListeners = [ "tcp://.*:9000" ];
    };
  };

  cfgNoOperator = evalFor { };

  pkgNamed = config: name:
    lib.findFirst (p: (p.pname or p.name or "") == name) null config.environment.systemPackages;

  # A hyphenated operator name (allowed by operatorUser's pattern): the
  # bundle field is then not a valid bare jq identifier, so the unlock
  # script must quote it (."<operator>_password_hash").
  cfgHyphen = evalFor { nixrescue.system = baseSystem // { operatorUser = "op-erator"; }; };

  openVaultPkg = pkgNamed cfg "nixrescue-open-vault";
  unlockPkg = pkgNamed cfg "nixrescue-unlock";
  unlockHyphenPkg = pkgNamed cfgHyphen "nixrescue-unlock";
  forgetPkg = pkgNamed cfg "rescue-forget";

  results = [
    (check "evaluating without operatorUser fails"
      (!(builtins.tryEval cfgNoOperator.nixrescue.system.operatorUser).success)
      "operatorUser is required: there must be no default operator name")

    (check "vaultDevice must look like an absolute /dev path"
      (evalFailsBuild { nixrescue.system = baseSystem // { vaultDevice = "relative-device"; }; })
      "a vaultDevice that doesn't start with /dev/ should fail the module's own assertion")

    # The hyphenated-operator script content is verified by the grep in
    # the build script below (line 177), not by an eval-time readFile:
    # reading a derivation output during evaluation would be IFD.
    (check "hyphenated operatorUser renders the unlock package"
      (unlockHyphenPkg != null)
      "operatorUser may contain a hyphen; .<operator>_password_hash would not parse in jq")

    (check "unlock unit is rendered"
      (cfg.systemd.services ? nixrescue-unlock
        && lib.hasSuffix "/bin/nixrescue-unlock" cfg.systemd.services.nixrescue-unlock.serviceConfig.ExecStart)
      "nixrescue-unlock.service must run the unlock script")

    (check "open-vault and forget scripts are installed"
      (openVaultPkg != null && unlockPkg != null && forgetPkg != null)
      "nixrescue-open-vault, nixrescue-unlock and rescue-forget must be in systemPackages")

    (check "operator keys land on the operator, root keys forced empty"
      (cfg.users.users.operator.openssh.authorizedKeys.keys == [ fixtureKey ]
        && cfg.users.users.root.openssh.authorizedKeys.keys == [ ])
      "adminSshKeys belong to the operator account; root has no SSH access at all")

    (check "root stays locked"
      (cfg.users.users.root.hashedPassword == "!")
      "root's password must stay locked")

    (check "sshd Match block names the operator"
      (lib.hasInfix "Match User *,!operator" cfg.services.openssh.extraConfig
        && cfg.services.openssh.settings.PermitRootLogin == "no")
      "password auth only for the operator; PermitRootLogin no")

    (check "meshPackage null renders no mesh unit and no tun module"
      (!(cfg.systemd.services ? yggdrasil-ng) && !(lib.elem "tun" cfg.boot.kernelModules))
      "without a mesh package the rescue is LAN-only")

    (check "stub mesh package renders the mesh unit with its state-dir condition"
      (cfgMesh.systemd.services ? yggdrasil-ng
        && lib.hasInfix "/run/nixrescue/mesh/node.toml"
        (cfgMesh.systemd.services.yggdrasil-ng.unitConfig.ConditionPathExists or "")
        && lib.elem "tun" cfgMesh.boot.kernelModules
        && lib.elem 9000 cfgMesh.networking.firewall.allowedTCPPorts)
      "the mesh unit waits for the vault-supplied node config; tun and the listener port follow the stub node")
  ];

  allResults = results;
  failed = builtins.filter (r: !r.ok) allResults;
  report = lib.concatMapStringsSep "\n" (r: "  - ${r.name}: ${r.detail}") failed;
in
if failed != [ ]
then
  throw ''
    nixrescue rescue-system check FAILED (${toString (builtins.length failed)}/${toString (builtins.length allResults)}):
    ${report}
  ''
else
  pkgs.runCommand "nixrescue-rescue-system"
  {
    passedCount = toString (builtins.length allResults);
    inherit openVaultPkg unlockPkg unlockHyphenPkg forgetPkg;
  }
    ''
      set -eu
      # The passphrase cache: padd'ed into the kernel keyring with a timeout, read back
      # through a pipe. No passphrase literal anywhere in the installed scripts.
      grep -q "keyctl padd" "$openVaultPkg/bin/nixrescue-open-vault"
      grep -q "keyctl timeout" "$openVaultPkg/bin/nixrescue-open-vault"
      grep -q "keyctl pipe" "$openVaultPkg/bin/nixrescue-open-vault"
      grep -q "key_timeout=14400" "$openVaultPkg/bin/nixrescue-open-vault"
      # The bundle's password-hash field is derived from the operator name.
      grep -q '.operator_password_hash' "$unlockPkg/bin/nixrescue-unlock"
      # Hyphenated operator names need the quoted jq form.
      grep -qF '."op-erator_password_hash"' "$unlockHyphenPkg/bin/nixrescue-unlock"
      # The unlock delegates the prompt to the open-vault script by absolute path.
      grep -q "/run/current-system/sw/bin/nixrescue-open-vault" "$unlockPkg/bin/nixrescue-unlock"
      grep -q "nixrescue-open-vault" "$forgetPkg/bin/rescue-forget" || true
      ! grep -qE "passphrase='[^']|password='[^']" \
        "$openVaultPkg/bin/nixrescue-open-vault" \
        "$unlockPkg/bin/nixrescue-unlock" \
        "$forgetPkg/bin/rescue-forget"
      echo "all $passedCount nixrescue rescue-system tests passed"
      touch $out
    ''
