# checks/selftest-vm-test.nix
#
# Requirement C, end to end on a REAL boot chain: OVMF loads a real UKI whose embedded command line
# carries `nixrescue.selftest`, the initrd resolves the slot and switches root, the self-test runs
# WITHOUT any human input or vault passphrase, writes its JSON result onto the ESP, and REBOOTS.
#
# The reboot is proven, not assumed: QEMU runs with `-no-reboot`, so a guest reset terminates the
# VM. The test then reads the JSON back from the disk image ON THE HOST (mtools at the ESP
# partition's byte offset) -- the guest cannot fake evidence the host did not find.
#
# The self-test waits in this check are raised (the 180 s production bound stays the default and is
# a watchdog, not a test hook) because hosted CI may run without KVM.
{ pkgs, lib, nixpkgs, nixrescueModule, overlayStoreModule, selftestModule, mkUki }:

let
  digestFile = "selftest-digest";
in
pkgs.testers.nixosTest {
  name = "nixrescue-selftest-mode";

  nodes.machine =
    { config, lib, ... }:
    let
      rescueSquashfs = pkgs.callPackage (nixpkgs + "/nixos/lib/make-squashfs.nix") {
        storeContents = [ config.system.build.toplevel ];
        comp = "zstd -Xcompression-level 3";
      };
      imageMeta = pkgs.runCommand "nixrescue-selftest-test-image-params" { } ''
        mkdir -p "$out"
        image_hash=$(sha256sum ${rescueSquashfs} | cut -d' ' -f1)
        image_size=$(stat -c%s ${rescueSquashfs})
        printf 'nixrescue.imageSha256=%s nixrescue.imageSize=%s\n' \
          "$image_hash" "$image_size" > "$out/kernel-params"
        printf '%s' "$image_hash" > "$out/digest"
      '';
      imageKernelParams = "${imageMeta}/kernel-params";
      selftestParams = pkgs.writeText "nixrescue-selftest-param" "nixrescue.selftest\n";
      # One parameter file: mkUki takes exactly one, and this is the signed self-test UKI's whole
      # difference from the normal one.
      ukiParams = pkgs.runCommand "nixrescue-selftest-uki-params" { } ''
        cat ${imageKernelParams} > "$out"
        cat ${selftestParams} >> "$out"
      '';
      builtUki = mkUki {
        inherit pkgs;
        name = "nixrescue-selftest-test";
        toplevel = config.system.build.toplevel;
        kernelParamFiles = [ ukiParams ];
      };

      # The signed PCR 11 policy for the exact self-test UKI this test boots. Generated on the
      # host (systemd-measure sign needs no TPM for this) so the guest can seal its test PSK to
      # the same measurement the production reconciler computes, then prove the real boot
      # measurement matches by decrypting it in the self-test.
      wifiPolicy = pkgs.runCommand "nixrescue-selftest-wifi-policy"
        {
          nativeBuildInputs = [ pkgs.openssl pkgs.binutils pkgs.systemd pkgs.coreutils pkgs.jq ];
        }
        ''
          set -euo pipefail
          mkdir -p "$out"
          openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$out/private.pem"
          openssl rsa -pubout -in "$out/private.pem" -out "$out/public.pem"
          # The same extraction as the production seal (lib/mkReconciler.nix): every section
          # systemd-stub measures, taken from the PE header.
          uki_sections="$(objdump -h ${builtUki} | sed -n 's/^ *[0-9][0-9]* \(\.[^ ]*\) .*/\1/p')"
          measure_args=()
          for section in linux osrel cmdline initrd ucode splash dtb uname sbat pcrpkey; do
            grep -qxF -- ".$section" <<< "$uki_sections" || continue
            objcopy --dump-section ".$section=$TMPDIR/$section" ${builtUki} "$TMPDIR/discard.efi"
            test -e "$TMPDIR/$section"
            measure_args+=("--$section=$TMPDIR/$section")
          done
          ${pkgs.systemd}/lib/systemd/systemd-measure sign "''${measure_args[@]}" --bank=sha256 \
            --phase=enter-initrd:leave-initrd:sysinit:ready \
            --private-key="$out/private.pem" --public-key="$out/public.pem" \
            > "$out/signature.json"
          ${pkgs.systemd}/lib/systemd/systemd-measure calculate "''${measure_args[@]}" --bank=sha256 \
            > "$out/measure.txt"

          # The second boot's negative: a consistent seal whose prediction stops one phase short
          # (signature and seal record both say the ready value is the sysinit one), the shape of
          # the 2026-11-10 hardware failure. The boot measures the real ready value, so the
          # self-test must classify it as a PCR policy mismatch, not as a stale seal.
          ${pkgs.systemd}/lib/systemd/systemd-measure sign "''${measure_args[@]}" --bank=sha256 \
            --phase=enter-initrd:leave-initrd:sysinit \
            --private-key="$out/private.pem" --public-key="$out/public.pem" \
            > "$out/signature-short.json"
          mapfile -t pcr < <(sed -n 's/^11:sha256=//p' "$out/measure.txt")
          test "''${#pcr[@]}" -eq 4
          jq -n --arg uki "$(sha256sum ${builtUki} | cut -d' ' -f1)" \
            --arg i "''${pcr[0]}" --arg l "''${pcr[1]}" --arg s "''${pcr[2]}" \
            '{schema: "nixrescue-wifi-seal-v1", credential: "nixrescue-wifi", selftest_uki_sha256: $uki,
              pcr_bank: "sha256", pcr_index: 11,
              pcr11: {enter_initrd: $i, leave_initrd: $l, sysinit: $s, ready: $s}}' > "$out/seal-short.json"
          printf '%s' "''${pcr[3]}" > "$out/expected-ready"
        '';

      mkDisk = pkgs.runCommand "nixrescue-selftest-disk"
        {
          nativeBuildInputs = [
            pkgs.gptfdisk
            pkgs.dosfstools
            pkgs.mtools
            pkgs.gawk
            pkgs.coreutils
          ];
        }
        ''
          set -euo pipefail
          espSizeMiB=$(( ( 2 * $(stat -c%s ${builtUki}) ) / 1048576 + 24 ))
          slotSizeMiB=$(( ( $(stat -c%s ${rescueSquashfs}) / 1048576 ) + 16 ))

          truncate -s "''${espSizeMiB}MiB" esp.img
          mkfs.vfat -F32 -n NIXRESCUE esp.img
          mmd -i esp.img ::EFI ::EFI/BOOT ::EFI/Linux ::EFI/nixrescue ::EFI/nixrescue/wifi
          mcopy -i esp.img ${builtUki} ::EFI/BOOT/BOOTX64.EFI
          mcopy -i esp.img ${builtUki} ::EFI/Linux/nixrescue.efi
          mcopy -i esp.img ${wifiPolicy}/public.pem ::EFI/nixrescue/wifi/nixrescue-wifi.pcr-public-key.pem
          mcopy -i esp.img ${wifiPolicy}/signature.json ::EFI/nixrescue/wifi/nixrescue-wifi.pcr-signature.json
          mcopy -i esp.img ${wifiPolicy}/measure.txt ::EFI/nixrescue/wifi/test-measure.txt
          printf '%s' "nixrescue-a" > pointer-file
          mcopy -i esp.img pointer-file ::EFI/nixrescue/current

          diskSizeMiB=$(( 2 + espSizeMiB + slotSizeMiB ))
          truncate -s "''${diskSizeMiB}MiB" disk.img
          sgdisk -o disk.img
          sgdisk -n "1:0:+''${espSizeMiB}MiB" -t 1:ef00 -c 1:NIXRESCUE-ESP disk.img
          sgdisk -n "2:0:+''${slotSizeMiB}MiB" -t 2:8300 -c 2:nixrescue-a disk.img
          sgdisk -p disk.img 1>&2

          p1=$(sgdisk -i 1 disk.img | awk '/^First sector:/ {print $3}')
          p2=$(sgdisk -i 2 disk.img | awk '/^First sector:/ {print $3}')
          dd if=esp.img of=disk.img bs=512 seek="$p1" conv=notrunc status=none
          dd if=${rescueSquashfs} of=disk.img bs=512 seek="$p2" conv=notrunc status=none

          mkdir -p $out
          mv disk.img $out/disk.img
          printf '%s' "$(( p1 * 512 ))" > $out/esp-offset
          cat ${imageMeta}/digest > $out/${digestFile}
        '';
    in
    {
      imports = [ nixrescueModule overlayStoreModule selftestModule ];

      nixrescue = {
        enable = true;
        authorizedKeys = [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItest test-operator-key" ];
        ssh = {
          enable = true;
          tpm2Credential = false;
        };
        store = {
          slotDevices = [ "/dev/vda2" ];
          espDevice = "/dev/vda1";
        };
        # Hosted CI may have no KVM: give the checks room, keep the 180 s watchdog out of the way.
        selftest = {
          timeoutSec = 600;
          networkWaitSec = 180;
          sshdWaitSec = 180;
          wifi = {
            enable = true;
            ssid = "CORBET";
            credentialName = "nixrescue-wifi";
            credentialDir = "/EFI/nixrescue/wifi";
            connectTimeoutSec = 5;
          };
        };
      };

      environment.systemPackages = [ pkgs.systemd ];

      documentation.enable = false;
      documentation.nixos.enable = false;

      virtualisation.useEFIBoot = true;
      virtualisation.directBoot.enable = false;
      virtualisation.mountHostNixStore = false;
      virtualisation.fileSystems = lib.mkForce { };
      virtualisation.memorySize = 3072;
      virtualisation.cores = 2;
      virtualisation.tpm.enable = true;
      # Only the TCG-enabled firmware gives systemd-stub a TPM to measure the UKI into PCR 11;
      # nixpkgs' default OVMF is built without it and leaves PCR 11 at zero, which is how the
      # missing boot-phase measurements went unseen until real hardware (2026-11-10).
      virtualisation.efi.OVMF = pkgs.OVMFFull.fd;
      # A guest reset ENDS the VM: that is how this test proves the self-test rebooted.
      virtualisation.qemu.options = [ "-no-reboot" ];
      systemd.services.register-nix-paths.enable = false;

      # The ESP has no credential before this boot. Seal the test PSK to the SAME signed PCR 11
      # policy the production reconciler writes, so the self-test's normal Load path really
      # decrypts under the measured boot. The test PSK is random and lives in /run only.
      systemd.services.nixrescue-test-wifi-seal = {
        description = "test: seal the self-test WiFi credential against the booted UKI";
        wantedBy = [ "multi-user.target" ];
        before = [ "nixrescue-selftest.service" ];
        after = [ "systemd-pcrphase.service" ];
        unitConfig.ConditionKernelCommandLine = "nixrescue.selftest";
        serviceConfig = {
          Type = "oneshot";
        };
        # mount/umount are not on a NixOS unit's default PATH; the harness needs util-linux
        # explicitly (the production self-test gets it from its own runtimeInputs).
        path = [ pkgs.util-linux pkgs.coreutils pkgs.systemd ];
        script = ''
          set -euo pipefail
          mountpoint=/run/test-wifi-esp
          mkdir -p "$mountpoint"
          mount -o rw /dev/vda1 "$mountpoint"
          mkdir -p "$mountpoint/EFI/nixrescue/wifi"
          head -c 24 /dev/urandom | base64 > /run/test-wifi.psk
          cat /sys/class/tpm/tpm0/pcr-sha256/11 > "$mountpoint/EFI/nixrescue/wifi/test-actual.txt" 2>/dev/null || true
          printf 'test-wifi: expected PCR11:\n' > /dev/console
          cat "$mountpoint/EFI/nixrescue/wifi/test-measure.txt" > /dev/console 2>/dev/null || true
          printf 'test-wifi: actual PCR11=%s\n' "$(cat /sys/class/tpm/tpm0/pcr-sha256/11 2>/dev/null || echo unreadable)" > /dev/console
          creds="$(dirname "$(readlink -f /run/current-system/sw/bin/systemctl)")/systemd-creds"
          "$creds" encrypt --with-key=tpm2-with-public-key --tpm2-device=auto \
            --tpm2-public-key="$mountpoint/EFI/nixrescue/wifi/nixrescue-wifi.pcr-public-key.pem" --tpm2-public-key-pcrs=11 \
            --tpm2-signature="$mountpoint/EFI/nixrescue/wifi/nixrescue-wifi.pcr-signature.json" --name=nixrescue-wifi \
            /run/test-wifi.psk "$mountpoint/EFI/nixrescue/wifi/nixrescue-wifi.cred"
          chmod 0600 "$mountpoint/EFI/nixrescue/wifi/nixrescue-wifi.cred"
          # Diagnostics for the console log: the same decrypt the self-test runs, at debug level.
          SYSTEMD_LOG_LEVEL=debug "$creds" decrypt --tpm2-device=auto \
            --tpm2-public-key="$mountpoint/EFI/nixrescue/wifi/nixrescue-wifi.pcr-public-key.pem" \
            --tpm2-signature="$mountpoint/EFI/nixrescue/wifi/nixrescue-wifi.pcr-signature.json" --name=nixrescue-wifi \
            "$mountpoint/EFI/nixrescue/wifi/nixrescue-wifi.cred" /run/test-wifi.dbg > /run/test-wifi.dbg.log 2>&1 || true
          grep -v -E '^(WARNING|ERROR):esys' /run/test-wifi.dbg.log > "$mountpoint/EFI/nixrescue/wifi/test-decrypt-debug.txt" || true
          rm -f /run/test-wifi.dbg /run/test-wifi.dbg.log
          sync
          umount "$mountpoint"
          shred -u /run/test-wifi.psk
        '';
      };

      system.build.testDisk = mkDisk;
      system.build.testWifiPolicy = wifiPolicy;
    };

  testScript =
    { nodes, ... }:
    ''
      import json
      import os
      import shutil
      import subprocess

      disk_src = "${nodes.machine.system.build.testDisk}/disk.img"
      esp_offset = open("${nodes.machine.system.build.testDisk}/esp-offset").read().strip()
      digest = open("${nodes.machine.system.build.testDisk}/${digestFile}").read().strip()
      tmp_dir = os.environ.get("TMPDIR", "/tmp")
      disk = os.path.join(tmp_dir, "nixrescue-selftest-disk.img")
      shutil.copy(disk_src, disk)
      os.chmod(disk, 0o600)
      os.environ["NIX_DISK_IMAGE"] = disk

      machine.start()

      # The self-test reboots by itself; -no-reboot turns that reset into a QEMU exit.
      machine.wait_for_shutdown()

      result = subprocess.run(
          [
              "${pkgs.mtools}/bin/mtype",
              "-i", f"{disk}@@{esp_offset}",
              f"::EFI/nixrescue/selftest/{digest}.json",
          ],
          capture_output=True,
          text=True,
      )
      assert result.returncode == 0, f"no self-test JSON on the ESP: {result.stderr}"
      actual = subprocess.run(
          ["${pkgs.mtools}/bin/mtype", "-i", f"{disk}@@{esp_offset}",
           "::EFI/nixrescue/wifi/test-actual.txt"],
          capture_output=True, text=True,
      ).stdout.strip().lower()
      expected = open("${nodes.machine.system.build.testWifiPolicy}/expected-ready").read().strip().lower()
      print(f"PCR11 after systemd-pcrphase: actual={actual} expected ready={expected}")
      # The measured boot reaches exactly the value the seal predicts: systemd-stub measured the
      # UKI's sections and the pcrphase barriers measured enter-initrd, leave-initrd, sysinit and
      # ready. This is the property real hardware depends on.
      assert actual == expected, (actual, expected)
      def show_debug(label):
          got = subprocess.run(
              ["${pkgs.mtools}/bin/mtype", "-i", f"{disk}@@{esp_offset}",
               "::EFI/nixrescue/wifi/test-decrypt-debug.txt"],
              capture_output=True, text=True,
          )
          for line in (got.stdout or got.stderr).splitlines()[-25:]:
              print(f"{label} decrypt debug: {line}")
      show_debug("first boot")
      data = json.loads(result.stdout)
      assert data["release"] == digest, data
      assert data["slot"]["label"] == "nixrescue-a", data
      assert data["slot"]["mode"] == "RAM copy", data
      # The credential sealed to the host-computed policy unseals under the real measurement; the
      # VM has no WiFi interface, so the network check passes over the wired NIC.
      for name in ("slot_resolution", "ram_copy", "drivers", "block_devices", "wifi_credential", "network", "sshd", "esp_write"):
          assert name in data["checks"], (name, data)
          assert data["checks"][name]["ok"] is True, (name, data)
          assert isinstance(data["checks"][name]["ms"], int), (name, data)
      assert "unsealed ESP:" in data["checks"]["wifi_credential"]["detail"], data
      assert data["passed"] is True, data
      assert data["duration_ms"] >= 0, data
      print("self-test JSON verified on the host:", json.dumps(data)[:400])

      with subtest("a prediction the boot does not meet is a PCR policy mismatch, not a stale seal"):
          for src, dst in (("signature-short.json", "nixrescue-wifi.pcr-signature.json"),
                           ("seal-short.json", "nixrescue-wifi.seal.json")):
              subprocess.run(
                  ["${pkgs.mtools}/bin/mcopy", "-o", "-i", f"{disk}@@{esp_offset}",
                   f"${nodes.machine.system.build.testWifiPolicy}/{src}", f"::EFI/nixrescue/wifi/{dst}"],
                  check=True,
              )
          machine.start()
          machine.wait_for_shutdown()
          result = subprocess.run(
              ["${pkgs.mtools}/bin/mtype", "-i", f"{disk}@@{esp_offset}",
               f"::EFI/nixrescue/selftest/{digest}.json"],
              capture_output=True, text=True,
          )
          assert result.returncode == 0, f"no self-test JSON after the second boot: {result.stderr}"
          show_debug("second boot")
          data = json.loads(result.stdout)
          wifi = data["checks"]["wifi_credential"]
          print("second boot wifi_credential:", wifi)
          assert wifi["ok"] is False, data
          assert "[pcr-policy-mismatch]" in wifi["detail"], wifi
          assert "stale" not in wifi["detail"], wifi
          assert f"PCR11={expected}" in wifi["detail"], wifi
          # The errno text of this failure differs by systemd release (ENXIO in 261.0, ENOSTR in
          # 261.2); the class comes from systemd's debug message, so only the prefix is asserted.
          assert "Failed to unseal secret using TPM2" in wifi["detail"], wifi
          assert "equals sealed phase: none" in wifi["detail"], wifi
          assert data["checks"]["network"]["ok"] is True, data
          assert data["passed"] is False, data
    '';
}
