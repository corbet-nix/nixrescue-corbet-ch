# checks/ssh-credential.nix
#
# The rescue's sshd starts only on a host key that the TPM has sealed. The command of the evaluated unit runs here with
# the real systemd-creds and a software TPM (an ordinary process, no VM): on a sealed key, on one that was never sealed
# (systemd's null key), and on none.

{ pkgs, nixpkgs, nixrescueModule }:

let
  lib = pkgs.lib;

  cfg = (import (nixpkgs + "/nixos/lib/eval-config.nix") {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      nixrescueModule
      {
        nixrescue = {
          enable = true;
          authorizedKeys = [ "ssh-ed25519 AAAAtest operator" ];
          ssh.enable = true;
        };
        boot.loader.grub.enable = false;
        fileSystems."/" = { device = "none"; fsType = "tmpfs"; };
        system.stateVersion = "25.05";
      }
    ];
  }).config;

  name = cfg.nixrescue.ssh.credentialName;
  creds = "${cfg.systemd.package}/bin/systemd-creds";
  # Without a command of its own the unit starts sshd on whatever systemd has opened.
  condition = lib.replaceStrings [ "/run/credentials/@encrypted/" ] [ "delivered/" ]
    (cfg.systemd.services.sshd.serviceConfig.ExecStartPre or "true");
in
pkgs.runCommand "nixrescue-ssh-credential" { nativeBuildInputs = [ pkgs.fakeroot pkgs.swtpm ]; } ''
  export SYSTEMD_TPM2_DEVICE=swtpm:path=$PWD/tpm.sock
  mkdir state delivered
  swtpm socket --tpm2 --daemon --tpmstate dir=state --flags startup-clear \
    --server type=unixio,path=tpm.sock --ctrl type=unixio,path=tpm.sock.ctrl
  echo "a private key" > key

  # systemd-creds does the work itself only for root; everybody else is sent to a service.
  deliver() { fakeroot -- ${creds} --name=${name} --with-key="$1" --tpm2-pcrs= encrypt key delivered/${name}; }
  sshd_may_start() { fakeroot -- sh -c ${lib.escapeShellArg condition}; }
  fail() { echo "FAIL: $*"; exit 1; }

  deliver tpm2
  sshd_may_start || fail "a sealed host key is refused"
  deliver null
  ! sshd_may_start || fail "a host key that was never sealed is accepted"
  rm delivered/${name}
  ! sshd_may_start || fail "sshd starts without a delivered host key"
  touch $out
''
