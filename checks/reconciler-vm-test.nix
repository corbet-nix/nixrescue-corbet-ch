{ pkgs, lib, mkReconciler }:

let
  mkFakeUki = name: initPath: metadata: extraCmdline:
    pkgs.runCommand "${name}.efi" { nativeBuildInputs = [ pkgs.binutils ]; } ''
      printf 'init=${initPath} nixrescue.imageSha256=%s nixrescue.imageSize=%s${extraCmdline}\0' \
        "$(cat ${metadata}/image-sha256)" "$(cat ${metadata}/image-size)" > cmdline
      objcopy --add-section .cmdline=cmdline \
        ${pkgs.systemd}/lib/systemd/boot/efi/linuxx64.efi.stub "$out"
      test "$(head -c2 "$out")" = MZ
      objcopy --dump-section .cmdline=extracted "$out"
      grep -Fq '${initPath}' extracted
    '';

  mkFakeRelease = name: hash:
    let
      initPath = "/nix/store/${hash}-${name}/init";
      image = pkgs.runCommand "${name}.squashfs" {
        nativeBuildInputs = [ pkgs.squashfsTools ];
      } ''
        mkdir -p "root/${hash}-${name}"
        touch "root/${hash}-${name}/init" root/nix-path-registration
        mksquashfs root "$out" -noappend -comp zstd -quiet
      '';
      metadata = pkgs.runCommand "${name}-image-metadata" { } ''
        mkdir -p "$out"
        sha256sum ${image} | cut -d' ' -f1 > "$out/image-sha256"
        stat -c%s ${image} > "$out/image-size"
      '';
      uki = mkFakeUki name initPath metadata "";
      # The self-test entry: the same release plus the option the reconciler requires.
      ukiSelftest = mkFakeUki "${name}-selftest" initPath metadata " nixrescue.selftest";
    in
    pkgs.runCommand "${name}-release" { } ''
      mkdir -p "$out"
      ln -s ${image} "$out/image"
      ln -s ${uki} "$out/uki.efi"
      ln -s ${ukiSelftest} "$out/uki-selftest.efi"
      ln -s ${metadata}/image-sha256 "$out/image-sha256"
      ln -s ${metadata}/image-size "$out/image-size"
      printf '%s\n' '${initPath}' > "$out/init-path"
      printf '%s\n' '/nix/store/${hash}-${name}' > "$out/toplevel-path"
    '';

  oldRelease = mkFakeRelease "rescue-old" "00000000000000000000000000000000";
  previousRelease = mkFakeRelease "rescue-previous" "11111111111111111111111111111111";
  newRelease = mkFakeRelease "rescue-new" "22222222222222222222222222222222";

  # Test-only key material: it exists solely in this VM derivation to exercise the exact
  # sbsign/sbverify path. Production private keys must never be Nix store inputs.
  testPki = pkgs.runCommand "nixrescue-test-pki" {
    nativeBuildInputs = [ pkgs.openssl ];
  } ''
    mkdir -p "$out"
    openssl req -new -x509 -newkey rsa:2048 -nodes -days 1 \
      -subj /CN=nixrescue-reconciler-test/ \
      -keyout "$out/db.key" -out "$out/db.pem"
  '';
  signUki = name: uki:
    pkgs.runCommand "${name}-signed.efi" { nativeBuildInputs = [ pkgs.sbsigntool ]; } ''
      sbsign --key ${testPki}/db.key --cert ${testPki}/db.pem \
        --output "$out" ${uki}
      sbverify --cert ${testPki}/db.pem "$out"
    '';
  oldSignedUki = signUki "rescue-old" "${oldRelease}/uki.efi";
  previousSignedUki = signUki "rescue-previous" "${previousRelease}/uki.efi";

  reconciler = mkReconciler {
    inherit pkgs;
    name = "vm-test";
    release = newRelease;
    slots = [
      "/dev/disk/by-partlabel/nixrescue-test-a"
      "/dev/disk/by-partlabel/nixrescue-test-b"
      "/dev/disk/by-partlabel/nixrescue-test-c"
    ];
    espMountPoint = "/mnt/nixrescue-test-esp";
    espFileName = "nixrescue-test.efi";
    historyKeep = 3;
    signing = {
      enable = true;
      dbKey = "${testPki}/db.key";
      dbCert = "${testPki}/db.pem";
    };
  };

  singleReconciler = mkReconciler {
    inherit pkgs;
    name = "single-vm-test";
    release = newRelease;
    slots = [ "/dev/disk/by-partlabel/nixrescue-test-single" ];
    updateMode = "in-place";
    espMountPoint = "/mnt/nixrescue-test-single-esp";
    espFileName = "nixrescue-test-single.efi";
    historyKeep = 1;
    signing = {
      enable = true;
      dbKey = "${testPki}/db.key";
      dbCert = "${testPki}/db.pem";
    };
  };

  # The B bookkeeping reconcilers. The B command is never run here (it needs QEMU); these checks
  # prove what the reconciler records and announces, which is what decides whether B runs at all.
  neverRun = { command = "${pkgs.coreutils}/bin/false"; };

  # An in-place (one-slot) medium: B is recorded evidence, publication does not wait for it.
  bSingleReconciler = mkReconciler {
    inherit pkgs;
    name = "bstatus-single-vm-test";
    release = newRelease;
    slots = [ "/dev/disk/by-partlabel/nixrescue-test-bstatus" ];
    updateMode = "in-place";
    espMountPoint = "/mnt/nixrescue-test-bstatus-esp";
    espFileName = "nixrescue-test-bstatus.efi";
    historyKeep = 1;
    signing = {
      enable = true;
      dbKey = "${testPki}/db.key";
      dbCert = "${testPki}/db.pem";
    };
    selfTest.vmTest = neverRun;
  };

  # An atomic A/B/C medium: B gates publication of the new UKI and the pointer.
  bGateReconciler = mkReconciler {
    inherit pkgs;
    name = "bstatus-gate-vm-test";
    release = newRelease;
    slots = [
      "/dev/disk/by-partlabel/nixrescue-test-gate-a"
      "/dev/disk/by-partlabel/nixrescue-test-gate-b"
      "/dev/disk/by-partlabel/nixrescue-test-gate-c"
    ];
    espMountPoint = "/mnt/nixrescue-test-gate-esp";
    espFileName = "nixrescue-test-gate.efi";
    historyKeep = 3;
    signing = {
      enable = true;
      dbKey = "${testPki}/db.key";
      dbCert = "${testPki}/db.pem";
    };
    selfTest.vmTest = neverRun;
  };
in
pkgs.testers.nixosTest {
  name = "nixrescue-reconciler-modes";

  nodes.machine = {
    boot.kernelModules = [ "loop" ];
    environment.systemPackages = [
      pkgs.binutils
      pkgs.coreutils
      pkgs.dosfstools
      pkgs.gptfdisk
      pkgs.sbsigntool
      pkgs.util-linux
      reconciler
      singleReconciler
      bSingleReconciler
      bGateReconciler
    ];
    virtualisation.memorySize = 768;
    system.stateVersion = lib.trivial.release;
  };

  testScript = ''
    machine.start()
    machine.wait_for_unit("multi-user.target")

    with subtest("create a real ESP plus three raw GPT rescue slots"):
        machine.succeed("""
          set -euo pipefail
          truncate -s 320M /tmp/rescue-medium.img
          sgdisk -o /tmp/rescue-medium.img
          sgdisk -n 1:0:+64M -t 1:ef00 -c 1:nixrescue-test-esp /tmp/rescue-medium.img
          sgdisk -n 2:0:+64M -t 2:8300 -c 2:nixrescue-test-a /tmp/rescue-medium.img
          sgdisk -n 3:0:+64M -t 3:8300 -c 3:nixrescue-test-b /tmp/rescue-medium.img
          sgdisk -n 4:0:+64M -t 4:8300 -c 4:nixrescue-test-c /tmp/rescue-medium.img
          losetup --find --show --partscan /tmp/rescue-medium.img > /tmp/rescue-loop
          udevadm settle
          mkfs.vfat -F32 /dev/disk/by-partlabel/nixrescue-test-esp
          mkdir -p /mnt/nixrescue-test-esp
          mount /dev/disk/by-partlabel/nixrescue-test-esp /mnt/nixrescue-test-esp
          mkdir -p /mnt/nixrescue-test-esp/EFI/Linux
          dd if=${oldRelease}/image of=/dev/disk/by-partlabel/nixrescue-test-a bs=4M conv=fsync
          dd if=${previousRelease}/image of=/dev/disk/by-partlabel/nixrescue-test-b bs=4M conv=fsync
          cp ${oldSignedUki} /mnt/nixrescue-test-esp/EFI/Linux/nixrescue-test.efi
          cp ${previousSignedUki} /mnt/nixrescue-test-esp/EFI/Linux/nixrescue-test-prev.efi
          sync
        """)

    with subtest("the manifest artifact is an exact authority boundary"):
        machine.fail("${lib.getExe reconciler} /nix/store/00000000000000000000000000000000-wrong-release")

    with subtest("write only the safe third slot and rotate verified UKIs"):
        machine.succeed("${lib.getExe reconciler} ${newRelease}")
        machine.succeed("""
          set -euo pipefail
          size=$(stat -Lc%s ${newRelease}/image)
          head -c "$size" /dev/disk/by-partlabel/nixrescue-test-c > /tmp/written-image
          cmp ${newRelease}/image /tmp/written-image
          sbverify --cert ${testPki}/db.pem /mnt/nixrescue-test-esp/EFI/Linux/nixrescue-test.efi
          cmp ${oldSignedUki} /mnt/nixrescue-test-esp/EFI/Linux/nixrescue-test-prev.efi
          cmp ${previousSignedUki} /mnt/nixrescue-test-esp/EFI/Linux/nixrescue-test-prev-2.efi
          objcopy --dump-section .cmdline=/tmp/current-cmdline \
            /mnt/nixrescue-test-esp/EFI/Linux/nixrescue-test.efi /tmp/discard-current
          grep -Fq '/nix/store/22222222222222222222222222222222-rescue-new/init' /tmp/current-cmdline
          test "$(cat /mnt/nixrescue-test-esp/EFI/nixrescue/current)" = nixrescue-test-c
        """)

    with subtest("a successful repeat pass is idempotent"):
        before = machine.succeed("sha256sum /mnt/nixrescue-test-esp/EFI/Linux/nixrescue-test.efi")
        machine.succeed("${lib.getExe reconciler} ${newRelease}")
        after = machine.succeed("sha256sum /mnt/nixrescue-test-esp/EFI/Linux/nixrescue-test.efi")
        assert before == after

    with subtest("an unchanged release is verified cheaply and a changed medium is not trusted"):
        machine.succeed("test -r /var/lib/nixrescue/vm-test/coherent")
        out = machine.succeed("${lib.getExe reconciler} ${newRelease} 2>&1")
        assert "cheap check" in out, out
        # Corrupting the first block of the recorded slot, or the ESP file, forces the full path.
        machine.succeed("printf X | dd of=/dev/disk/by-partlabel/nixrescue-test-c bs=1 seek=40 conv=notrunc,fsync")
        out = machine.succeed("${lib.getExe reconciler} ${newRelease} 2>&1")
        assert "cheap check" not in out, out
        # An explicit full verification never takes the shortcut.
        out = machine.succeed("NIXRESCUE_FULL_VERIFY=1 ${lib.getExe reconciler} ${newRelease} 2>&1")
        assert "cheap check" not in out, out
        out = machine.succeed("${lib.getExe reconciler} ${newRelease} 2>&1")
        assert "cheap check" in out, out

    with subtest("create an independent ESP plus the one permitted raw rescue slot"):
        machine.succeed("""
          set -euo pipefail
          truncate -s 192M /tmp/rescue-single-medium.img
          sgdisk -o /tmp/rescue-single-medium.img
          sgdisk -n 1:0:+64M -t 1:ef00 -c 1:nixrescue-test-single-esp /tmp/rescue-single-medium.img
          sgdisk -n 2:0:+64M -t 2:8300 -c 2:nixrescue-test-single /tmp/rescue-single-medium.img
          losetup --find --show --partscan /tmp/rescue-single-medium.img > /tmp/rescue-single-loop
          udevadm settle
          mkfs.vfat -F32 /dev/disk/by-partlabel/nixrescue-test-single-esp
          mkdir -p /mnt/nixrescue-test-single-esp
          mount /dev/disk/by-partlabel/nixrescue-test-single-esp /mnt/nixrescue-test-single-esp
          mkdir -p /mnt/nixrescue-test-single-esp/EFI/Linux
          dd if=${oldRelease}/image of=/dev/disk/by-partlabel/nixrescue-test-single bs=4M conv=fsync
          cp ${oldSignedUki} /mnt/nixrescue-test-single-esp/EFI/Linux/nixrescue-test-single.efi
          sync
        """)

    with subtest("single-slot mode rejects the wrong manifest before changing either artifact"):
        before_slot = machine.succeed("sha256sum /dev/disk/by-partlabel/nixrescue-test-single")
        before_uki = machine.succeed("sha256sum /mnt/nixrescue-test-single-esp/EFI/Linux/nixrescue-test-single.efi")
        machine.fail("${lib.getExe singleReconciler} /nix/store/00000000000000000000000000000000-wrong-release")
        after_slot = machine.succeed("sha256sum /dev/disk/by-partlabel/nixrescue-test-single")
        after_uki = machine.succeed("sha256sum /mnt/nixrescue-test-single-esp/EFI/Linux/nixrescue-test-single.efi")
        assert before_slot == after_slot
        assert before_uki == after_uki

    with subtest("single-slot mode refuses to rewrite a mounted raw image"):
        machine.succeed("mkdir -p /mnt/nixrescue-test-single-visible && mount -t squashfs -o ro /dev/disk/by-partlabel/nixrescue-test-single /mnt/nixrescue-test-single-visible")
        before_slot = machine.succeed("sha256sum /dev/disk/by-partlabel/nixrescue-test-single")
        before_uki = machine.succeed("sha256sum /mnt/nixrescue-test-single-esp/EFI/Linux/nixrescue-test-single.efi")
        machine.fail("${lib.getExe singleReconciler} ${newRelease}")
        after_slot = machine.succeed("sha256sum /dev/disk/by-partlabel/nixrescue-test-single")
        after_uki = machine.succeed("sha256sum /mnt/nixrescue-test-single-esp/EFI/Linux/nixrescue-test-single.efi")
        assert before_slot == after_slot
        assert before_uki == after_uki
        machine.succeed("umount /mnt/nixrescue-test-single-visible")

    with subtest("a plausible but byte-corrupt new image is not mistaken for a completed retry"):
        machine.succeed("""
          set -euo pipefail
          size=$(stat -Lc%s ${newRelease}/image)
          dd if=${newRelease}/image of=/dev/disk/by-partlabel/nixrescue-test-single bs=4M conv=fsync
          printf '\\001' | dd of=/dev/disk/by-partlabel/nixrescue-test-single bs=1 seek="$((size - 1))" conv=notrunc,fsync status=none
          mkdir -p /mnt/nixrescue-test-single-corrupt
          mount -t squashfs -o ro /dev/disk/by-partlabel/nixrescue-test-single /mnt/nixrescue-test-single-corrupt
          test -e /mnt/nixrescue-test-single-corrupt/22222222222222222222222222222222-rescue-new/init
          umount /mnt/nixrescue-test-single-corrupt
        """)

    with subtest("single-slot mode rewrites the sole slot and publishes its matching UKI last"):
        machine.succeed("${lib.getExe singleReconciler} ${newRelease}")
        machine.succeed("""
          set -euo pipefail
          size=$(stat -Lc%s ${newRelease}/image)
          head -c "$size" /dev/disk/by-partlabel/nixrescue-test-single > /tmp/written-single-image
          cmp ${newRelease}/image /tmp/written-single-image
          sbverify --cert ${testPki}/db.pem /mnt/nixrescue-test-single-esp/EFI/Linux/nixrescue-test-single.efi
          test ! -e /mnt/nixrescue-test-single-esp/EFI/Linux/nixrescue-test-single-prev.efi
          objcopy --dump-section .cmdline=/tmp/single-current-cmdline \
            /mnt/nixrescue-test-single-esp/EFI/Linux/nixrescue-test-single.efi /tmp/discard-single-current
          grep -Fq '/nix/store/22222222222222222222222222222222-rescue-new/init' /tmp/single-current-cmdline
          test "$(cat /mnt/nixrescue-test-single-esp/EFI/nixrescue/current)" = nixrescue-test-single
        """)

    with subtest("single-slot repeat reconciliation is idempotent"):
        before = machine.succeed("sha256sum /dev/disk/by-partlabel/nixrescue-test-single /mnt/nixrescue-test-single-esp/EFI/Linux/nixrescue-test-single.efi")
        machine.succeed("${lib.getExe singleReconciler} ${newRelease}")
        after = machine.succeed("sha256sum /dev/disk/by-partlabel/nixrescue-test-single /mnt/nixrescue-test-single-esp/EFI/Linux/nixrescue-test-single.efi")
        assert before == after

    # ── B bookkeeping across releases ────────────────────────────────────────────────────────────
    # A slot record said "pass" for a release that B never ran for. Earlier runs had written the new
    # image and died at the verifier BEFORE the record was saved; the next run found the declared
    # release already in the slot, and kept the older release's B result while overwriting only the
    # release column. A recorded result belongs to the release the record names. A different release
    # is untested: reset B and C, and announce B (pending-b) so that it actually runs.
    def bstatus_slots(state):
        # tab-separated: device, release, B, C, head hash of the slot
        return [l.split("\t") for l in machine.succeed("cat /var/lib/nixrescue/%s/slots" % state).splitlines()]

    new_digest = machine.succeed("cat ${newRelease}/image-sha256").strip()

    with subtest("create the in-place and the atomic media the B bookkeeping checks use"):
        machine.succeed("""
          set -euo pipefail
          truncate -s 192M /tmp/rescue-bstatus.img
          sgdisk -o /tmp/rescue-bstatus.img
          sgdisk -n 1:0:+64M -t 1:ef00 -c 1:nixrescue-test-bstatus-esp /tmp/rescue-bstatus.img
          sgdisk -n 2:0:+64M -t 2:8300 -c 2:nixrescue-test-bstatus /tmp/rescue-bstatus.img
          losetup --find --show --partscan /tmp/rescue-bstatus.img > /tmp/rescue-bstatus-loop
          truncate -s 320M /tmp/rescue-gate.img
          sgdisk -o /tmp/rescue-gate.img
          sgdisk -n 1:0:+64M -t 1:ef00 -c 1:nixrescue-test-gate-esp /tmp/rescue-gate.img
          sgdisk -n 2:0:+64M -t 2:8300 -c 2:nixrescue-test-gate-a /tmp/rescue-gate.img
          sgdisk -n 3:0:+64M -t 3:8300 -c 3:nixrescue-test-gate-b /tmp/rescue-gate.img
          sgdisk -n 4:0:+64M -t 4:8300 -c 4:nixrescue-test-gate-c /tmp/rescue-gate.img
          losetup --find --show --partscan /tmp/rescue-gate.img > /tmp/rescue-gate-loop
          udevadm settle
          mkfs.vfat -F32 /dev/disk/by-partlabel/nixrescue-test-bstatus-esp
          mkfs.vfat -F32 /dev/disk/by-partlabel/nixrescue-test-gate-esp
          mkdir -p /mnt/nixrescue-test-bstatus-esp /mnt/nixrescue-test-gate-esp
          mount /dev/disk/by-partlabel/nixrescue-test-bstatus-esp /mnt/nixrescue-test-bstatus-esp
          mount /dev/disk/by-partlabel/nixrescue-test-gate-esp /mnt/nixrescue-test-gate-esp
          mkdir -p /mnt/nixrescue-test-bstatus-esp/EFI/Linux /mnt/nixrescue-test-gate-esp/EFI/Linux
        """)

    with subtest("in-place: a B pass recorded for an older release does not survive a release change"):
        machine.succeed("""
          set -euo pipefail
          slot=/dev/disk/by-partlabel/nixrescue-test-bstatus
          esp=/mnt/nixrescue-test-bstatus-esp/EFI/Linux
          # The medium as the previous release left it: its image, its UKI, and a record that says B
          # and C both passed for it.
          dd if=${oldRelease}/image of="$slot" bs=4M conv=fsync
          cp ${oldSignedUki} "$esp/nixrescue-test-bstatus.efi"
          mkdir -p /var/lib/nixrescue/bstatus-single-vm-test
          head_hash="$(head -c 4194304 "$slot" | sha256sum | cut -d' ' -f1)"
          printf '%s\\t%s\\tpass\\tpass\\t%s\\n' "$slot" "$(cat ${oldRelease}/image-sha256)" "$head_hash" \
            > /var/lib/nixrescue/bstatus-single-vm-test/slots
          # The run that died: the new image reached the slot, the record was never updated.
          dd if=${newRelease}/image of="$slot" bs=4M conv=fsync
          sync
        """)
        machine.succeed("${lib.getExe bSingleReconciler} ${newRelease}")
        rows = bstatus_slots("bstatus-single-vm-test")
        assert len(rows) == 1, rows
        device, release, b, c, head = rows[0]
        assert release == new_digest, rows
        assert b == "pending", "B must not carry over from the older release: %r" % rows
        assert c == "none", "C must not carry over from the older release: %r" % rows
        # B is announced for the new release on exactly this slot, so the VM tool will run it.
        machine.succeed("""
          set -euo pipefail
          pending=/var/lib/nixrescue/bstatus-single-vm-test/pending-b
          grep -Fx "release=$(cat ${newRelease}/image-sha256)" "$pending"
          grep -Fx "device=/dev/disk/by-partlabel/nixrescue-test-bstatus" "$pending"
        """)
        # In-place publication is not gated: the new UKI is installed and the pointer published.
        machine.succeed("""
          set -euo pipefail
          sbverify --cert ${testPki}/db.pem /mnt/nixrescue-test-bstatus-esp/EFI/Linux/nixrescue-test-bstatus.efi
          objcopy --dump-section .cmdline=/tmp/bstatus-cmdline \
            /mnt/nixrescue-test-bstatus-esp/EFI/Linux/nixrescue-test-bstatus.efi /tmp/discard-bstatus
          grep -Fq '/nix/store/22222222222222222222222222222222-rescue-new/init' /tmp/bstatus-cmdline
          test "$(cat /mnt/nixrescue-test-bstatus-esp/EFI/nixrescue/current)" = nixrescue-test-bstatus
        """)

    with subtest("in-place: a repeat pass keeps the pending record and the one announcement"):
        before = machine.succeed("sha256sum /var/lib/nixrescue/bstatus-single-vm-test/slots /var/lib/nixrescue/bstatus-single-vm-test/pending-b")
        machine.succeed("${lib.getExe bSingleReconciler} ${newRelease}")
        after = machine.succeed("sha256sum /var/lib/nixrescue/bstatus-single-vm-test/slots /var/lib/nixrescue/bstatus-single-vm-test/pending-b")
        assert before == after, (before, after)

    with subtest("atomic: a stale B pass on a slot holding the new release does not publish it untested"):
        machine.succeed("""
          set -euo pipefail
          a=/dev/disk/by-partlabel/nixrescue-test-gate-a
          b=/dev/disk/by-partlabel/nixrescue-test-gate-b
          c=/dev/disk/by-partlabel/nixrescue-test-gate-c
          esp=/mnt/nixrescue-test-gate-esp/EFI/Linux
          dd if=${oldRelease}/image of="$a" bs=4M conv=fsync
          dd if=${previousRelease}/image of="$b" bs=4M conv=fsync
          cp ${oldSignedUki} "$esp/nixrescue-test-gate.efi"
          cp ${previousSignedUki} "$esp/nixrescue-test-gate-prev.efi"
          mkdir -p /var/lib/nixrescue/bstatus-gate-vm-test
          # Slot c last held the previous release, which passed B there.
          dd if=${previousRelease}/image of="$c" bs=4M conv=fsync
          head_hash="$(head -c 4194304 "$c" | sha256sum | cut -d' ' -f1)"
          printf '%s\\t%s\\tpass\\tnone\\t%s\\n' "$c" "$(cat ${previousRelease}/image-sha256)" "$head_hash" \
            > /var/lib/nixrescue/bstatus-gate-vm-test/slots
          # The run that died: the new image reached slot c, the record was never updated.
          dd if=${newRelease}/image of="$c" bs=4M conv=fsync
          sync
        """)
        machine.succeed("${lib.getExe bGateReconciler} ${newRelease}")
        rows = {r[0]: r for r in bstatus_slots("bstatus-gate-vm-test")}
        row = rows["/dev/disk/by-partlabel/nixrescue-test-gate-c"]
        assert row[1] == new_digest, rows
        assert row[2] == "pending", "the previous release's B pass must not cover the new release: %r" % rows
        assert row[3] == "none", rows
        machine.succeed("""
          set -euo pipefail
          pending=/var/lib/nixrescue/bstatus-gate-vm-test/pending-b
          grep -Fx "release=$(cat ${newRelease}/image-sha256)" "$pending"
          grep -Fx "device=/dev/disk/by-partlabel/nixrescue-test-gate-c" "$pending"
          # Untested: the installed rescue and the pointer stay exactly as they were.
          cmp ${oldSignedUki} /mnt/nixrescue-test-gate-esp/EFI/Linux/nixrescue-test-gate.efi
          cmp ${previousSignedUki} /mnt/nixrescue-test-gate-esp/EFI/Linux/nixrescue-test-gate-prev.efi
          test ! -e /mnt/nixrescue-test-gate-esp/EFI/nixrescue/current
        """)
  '';
}
