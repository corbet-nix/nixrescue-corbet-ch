# Build (and therefore shellcheck) every generated self-test tool of lib.mkReconciler.
# The reconciler itself is covered by the existing `reconciler-script` check.
{ pkgs, mkReconciler }:

let
  fakeRelease = pkgs.runCommand "nixrescue-fake-selftest-release" { } ''
    mkdir -p "$out"
    touch "$out/image" "$out/uki.efi" "$out/uki-selftest.efi" "$out/init-path"
    printf '%064d\n' 0 > "$out/image-sha256"
    printf '1\n' > "$out/image-size"
  '';
  fakeSops = pkgs.writeText "nixrescue-fake-sops.yaml" ''
    wifi:
      - ssid: nixrescue-test
        psk: test-only
    wifi_pcr_private_key: test-only
  '';
  fakePcrKey = pkgs.writeText "nixrescue-fake-pcr-key.enc.yaml" "wifi_pcr_private_key: test-only";
  fakePublicKey = pkgs.writeText "nixrescue-fake-pcr-public-key.pem" "not-a-real-key";
  mk = selfTest: mkReconciler {
    inherit pkgs selfTest;
    name = "tools-check";
    release = fakeRelease;
    slots = [
      "/dev/disk/by-partlabel/nixrescue-a"
      "/dev/disk/by-partlabel/nixrescue-b"
      "/dev/disk/by-partlabel/nixrescue-c"
    ];
  };
  r = mk {
    vmTest = { command = "${pkgs.coreutils}/bin/true"; };
  };
  rw = mk {
    vmTest = { command = "${pkgs.coreutils}/bin/true"; };
    wifi = {
      ssid = "nixrescue-test";
      sopsFile = fakeSops;
      pcrKeyFile = fakePcrKey;
      pcrPublicKey = fakePublicKey;
      sopsAgeKeyFile = "/run/does-not-exist/age.key";
    };
  };
  # An empty WiFi SSID must be refused at mkReconciler call time, like a
  # missing one: the assert used to check presence only.
  emptySsidFails = !(builtins.tryEval (builtins.seq
    (mk {
      vmTest = { command = "${pkgs.coreutils}/bin/true"; };
      wifi = {
        ssid = "";
        sopsFile = fakeSops;
        pcrKeyFile = fakePcrKey;
        pcrPublicKey = fakePublicKey;
      };
    }).drvPath
    true)).success;
  checkTools = tools:
    assert emptySsidFails;
    pkgs.runCommand "nixrescue-selftest-tools" { } ''
      for package in ${builtins.concatStringsSep " " tools}; do
        test -n "$(ls "$package/bin")"
        test -x "$package/bin/$(ls "$package/bin" | head -n1)"
      done
      touch "$out"
    '';
in
checkTools [
  r.passthru.selfTest.record
  r.passthru.selfTest.arm
  r.passthru.selfTest.maintain
  r.passthru.selfTest.boot
  r.passthru.selfTest.vm
  rw.passthru.selfTest.wifi
]
