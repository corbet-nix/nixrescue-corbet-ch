# checks/selftest-arm-test.nix
#
# The arm tool (lib/mkReconciler.nix, passthru.selfTest.arm) against real EFI variables: OVMF
# provides efivarfs, a GPT ESP on a loop device carries the installed UKI, and the tool's
# `bootctl set-oneshot` writes LoaderEntryOneShot for real. The rule under test (2026-11-10): a
# self-test boot that consumed its one-shot but left no new result on the ESP is recorded as a
# FAILED self-test, not as "not tested yet"; a new result, a still-pending one-shot, or an armed
# record from before the rule is never judged. Re-arming after a failure stays (Julian: test boots
# are wanted).
#
# A new boot is simulated by rewriting the armed record's boot id; systemd-boot's consumption of
# the one-shot by deleting the variable, exactly what systemd-boot does when it boots the entry.
{ pkgs, lib, mkReconciler }:

let
  digest = "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90";
  mkFakeUki = name: extra: pkgs.runCommand "${name}.efi" { nativeBuildInputs = [ pkgs.binutils ]; } ''
    printf 'nixrescue.imageSha256=%s nixrescue.imageSize=1 init=/nix/store/00000000000000000000000000000000-rescue/init%s' \
      ${digest} ${lib.escapeShellArg extra} > cmdline
    objcopy --add-section .cmdline=cmdline \
      ${pkgs.systemd}/lib/systemd/boot/efi/linuxx64.efi.stub "$out"
  '';
  release = pkgs.runCommand "nixrescue-arm-test-release" { } ''
    mkdir -p "$out"
    printf 'x' > "$out/image"
    printf '%s\n' ${digest} > "$out/image-sha256"
    printf '1\n' > "$out/image-size"
    printf '/nix/store/00000000000000000000000000000000-rescue/init\n' > "$out/init-path"
    ln -s ${mkFakeUki "rescue" ""} "$out/uki.efi"
    ln -s ${mkFakeUki "rescue-selftest" " nixrescue.selftest"} "$out/uki-selftest.efi"
  '';
  reconciler = mkReconciler {
    inherit pkgs release;
    name = "armtest";
    slots = [ "/dev/disk/by-partlabel/armtest-slot" ];
    updateMode = "in-place";
    historyKeep = 1;
    espMountPoint = "/mnt/armtest-esp";
    selfTest = { };
    stateDir = "/var/lib/nixrescue-armtest";
  };
  arm = "${reconciler.passthru.selfTest.arm}/bin/nixrescue-selftest-arm-armtest";
in
pkgs.testers.nixosTest {
  name = "nixrescue-selftest-arm";

  nodes.machine = {
    virtualisation.useEFIBoot = true;
    virtualisation.memorySize = 768;
    environment.systemPackages = [ pkgs.gptfdisk pkgs.dosfstools pkgs.util-linux pkgs.jq ];
    system.stateVersion = lib.trivial.release;
  };

  testScript = ''
    import json

    esp = "/mnt/armtest-esp"
    state = "/var/lib/nixrescue-armtest"
    result = f"{esp}/EFI/nixrescue/selftest/${digest}.json"
    var = "/sys/firmware/efi/efivars/LoaderEntryOneShot-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f"

    def oneshot():
        return machine.succeed(f"if [ -e {var} ]; then tail -c +5 {var} | tr -d '\\000'; fi").strip()

    def armed():
        return machine.succeed(f"cat {state}/armed").split()

    def pretend_new_boot():
        # The armed record now names another boot; systemd-boot consumed the one-shot.
        rel, _boot, res = armed()
        machine.succeed(f"printf '%s %s %s\\n' {rel} 00000000-0000-0000-0000-000000000000 {res} > {state}/armed")
        machine.succeed(f"bootctl --esp-path={esp} set-oneshot '''")
        assert oneshot() == "", oneshot()

    machine.start()
    machine.wait_for_unit("multi-user.target")

    with subtest("a GPT ESP with the installed rescue UKI, and a boot loader that announced itself"):
        machine.succeed("""
          set -euo pipefail
          truncate -s 96M /tmp/armtest.img
          sgdisk -o /tmp/armtest.img
          sgdisk -n 1:0:+64M -t 1:ef00 -c 1:armtest-esp /tmp/armtest.img
          sgdisk -n 2:0:+16M -t 2:8300 -c 2:armtest-slot /tmp/armtest.img
          losetup --find --show --partscan /tmp/armtest.img
          udevadm settle
          mkfs.vfat -F32 /dev/disk/by-partlabel/armtest-esp
          mkdir -p /mnt/armtest-esp
          mount /dev/disk/by-partlabel/armtest-esp /mnt/armtest-esp
          mkdir -p /mnt/armtest-esp/EFI/Linux
          cp ${release}/uki.efi /mnt/armtest-esp/EFI/Linux/nixrescue.efi
        """)
        # bootctl only writes loader variables when a boot loader announced itself (LoaderInfo);
        # OVMF's direct kernel boot has none, so the test announces one. At OS runtime UEFI only
        # creates non-volatile variables: attributes NV|BS|RT (0x07).
        machine.succeed("printf '\\x07\\x00\\x00\\x00t\\x00e\\x00s\\x00t\\x00\\x00\\x00' > /sys/firmware/efi/efivars/LoaderInfo-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f")

    with subtest("arming sets the one-shot and records the result's hash at arming time"):
        machine.succeed("${arm}")
        assert oneshot() == "nixrescue-selftest.efi", oneshot()
        rel, boot, res = armed()
        assert rel == "${digest}", armed()
        assert boot == machine.succeed("cat /proc/sys/kernel/random/boot_id").strip()
        assert res == "-", armed()
        machine.succeed(f"test -s {esp}/EFI/Linux/nixrescue-selftest.efi")
        # Once per boot: a second run changes nothing.
        before = machine.succeed(f"cat {state}/armed")
        machine.succeed("${arm}")
        assert machine.succeed(f"cat {state}/armed") == before

    with subtest("a consumed one-shot that left no result is a failed self-test, and the next boot is armed again"):
        pretend_new_boot()
        machine.succeed("${arm}")
        data = json.loads(machine.succeed(f"cat {result}"))
        assert data["passed"] is False and data["synthetic"] is True, data
        assert "left no result" in data["checks"]["completed"]["detail"], data
        assert json.loads(machine.succeed(f"cat {state}/selftest/${digest}.json")) == data
        assert oneshot() == "nixrescue-selftest.efi", oneshot()
        assert armed()[2] == machine.succeed(f"sha256sum {result} | cut -d' ' -f1").strip(), armed()

    with subtest("a result the rescue wrote is never overridden"):
        machine.succeed(f"""printf '%s' '{{"release":"${digest}","passed":false,"checks":{{"network":{{"ok":false}}}}}}' > {result}""")
        own = machine.succeed(f"sha256sum {result}")
        pretend_new_boot()
        machine.succeed("${arm}")
        assert machine.succeed(f"sha256sum {result}") == own
        assert oneshot() == "nixrescue-selftest.efi", oneshot()

    with subtest("a one-shot that was not consumed is not judged"):
        rel, _boot, res = armed()
        machine.succeed(f"printf '%s %s %s\\n' {rel} 00000000-0000-0000-0000-000000000000 {res} > {state}/armed")
        own = machine.succeed(f"sha256sum {result}")
        machine.succeed("${arm}")
        assert machine.succeed(f"sha256sum {result}") == own

    with subtest("an armed record from before the rule (two fields) is not judged"):
        machine.succeed(f"printf '%s %s\\n' ${digest} 00000000-0000-0000-0000-000000000000 > {state}/armed")
        machine.succeed(f"bootctl --esp-path={esp} set-oneshot '''")
        own = machine.succeed(f"sha256sum {result}")
        machine.succeed("${arm}")
        assert machine.succeed(f"sha256sum {result}") == own
        assert len(armed()) == 3, armed()

    with subtest("a passed self-test removes the self-test entry and clears the one-shot"):
        machine.succeed(f"""printf '%s' '{{"release":"${digest}","passed":true}}' > {state}/selftest/${digest}.json""")
        pretend_new_boot()
        machine.succeed(f"bootctl --esp-path={esp} set-oneshot nixrescue-selftest.efi")
        machine.succeed("${arm}")
        assert oneshot() == "", oneshot()
        machine.fail(f"test -e {esp}/EFI/Linux/nixrescue-selftest.efi")
  '';
}
