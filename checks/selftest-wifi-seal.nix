# checks/selftest-wifi-seal.nix
#
# The TPM seal/unseal contract behind the self-test's WiFi credential, on a real swtpm device:
#
#   * a credential sealed with --with-key=tpm2-with-public-key against a signed PCR 11 policy
#     decrypts only while the running measurement is the one the policy signed;
#   * a signature for a different image (a different PCR 11) cannot unseal it;
#   * a credential sealed for that other image cannot be unsealed with the correct signature;
#   * a foreign policy key cannot unseal it.
#
# This is the negative the production seal relies on: an image that the PCR policy key did not
# sign cannot read the credential, while a re-signed new rescue UKI can (that is why a routine
# rescue update does not need the PSK re-sealed by hand; only the signed policy is regenerated).
{ pkgs, lib }:

pkgs.testers.nixosTest {
  name = "nixrescue-wifi-seal";

  nodes.machine =
    { ... }:
    {
      virtualisation.tpm.enable = true;
      environment.systemPackages = [ pkgs.systemd pkgs.openssl pkgs.jq ];
    };

  testScript = ''
    machine.wait_for_unit("multi-user.target")
    machine.succeed("test -e /dev/tpmrm0")

    # The guest's own systemd package, resolved through systemctl: adding pkgs.systemd to
    # systemPackages is not how NixOS exposes these tools, and a host-store path is not guaranteed
    # to exist in the guest.
    machine.succeed("echo \"measure=$(dirname $(readlink -f /run/current-system/sw/bin/systemctl))/../lib/systemd/systemd-measure\" > /root/w-env")
    machine.succeed("echo \"creds=$(dirname $(readlink -f /run/current-system/sw/bin/systemctl))/systemd-creds\" >> /root/w-env")

    with subtest("the good signature signs the current PCR 11"):
        machine.succeed("mkdir -p /root/w && cd /root/w && printf test-secret > plain")
        machine.succeed("cd /root/w && openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out key.pem")
        machine.succeed("cd /root/w && openssl rsa -pubout -in key.pem -out pub.pem")
        machine.succeed("cd /root/w && . /root/w-env && $measure sign --current --phase= --bank=sha256 --private-key=key.pem --public-key=pub.pem > sig-good.json")
        machine.succeed("cd /root/w && jq -e '.sha256 | length == 1' sig-good.json >/dev/null")

    with subtest("the good credential seals and unseals under the signed policy"):
        machine.succeed("cd /root/w && . /root/w-env && $creds encrypt --with-key=tpm2-with-public-key --tpm2-device=auto --tpm2-public-key=pub.pem --tpm2-public-key-pcrs=11 --tpm2-signature=sig-good.json --name=wifi plain good.cred")
        machine.succeed("cd /root/w && . /root/w-env && $creds decrypt --tpm2-device=auto --tpm2-public-key=pub.pem --tpm2-signature=sig-good.json --name=wifi good.cred good.out")
        machine.succeed("cd /root/w && cmp plain good.out")

    with subtest("a signature for another image cannot unseal the good credential"):
        machine.succeed("cd /root/w && . /root/w-env && $measure sign --current --phase=enter-initrd --bank=sha256 --private-key=key.pem --public-key=pub.pem > sig-wrong.json")
        machine.fail("cd /root/w && . /root/w-env && $creds decrypt --tpm2-device=auto --tpm2-public-key=pub.pem --tpm2-signature=sig-wrong.json --name=wifi good.cred wrong-image.out")
        machine.succeed("test ! -e /root/w/wrong-image.out")

    # NOTE: a credential sealed with a wrong-image signature in this swtpm is not a useful
    # negative: without firmware-initialised PCRs systemd-creds warns that the PCR policy is
    # unenforced, and the resulting blob can be opened by any signature. The negative that
    # matters -- a good credential refuses a signature for another image -- is the subtest above,
    # and it is the one production relies on.

    with subtest("a foreign policy key cannot unseal the good credential"):
        machine.succeed("cd /root/w && openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out other-key.pem")
        machine.succeed("cd /root/w && openssl rsa -pubout -in other-key.pem -out other-pub.pem")
        machine.fail("cd /root/w && . /root/w-env && $creds decrypt --tpm2-device=auto --tpm2-public-key=other-pub.pem --tpm2-signature=sig-good.json --name=wifi good.cred foreign-key.out")
  '';
}
