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
# THE WiFi PATH IS REAL. The VM has no wired NIC at all. Two mac80211_hwsim radios appear only
# seconds AFTER the self-test started (the shape of a real driver binding its firmware
# asynchronously); one is an access point (hostapd, SSID nixrescue-test, the PSK the test sealed into the
# TPM) with DHCP, the other is the station NetworkManager manages. The network check can therefore
# pass only if the self-test unsealed the credential, waited for the late radio, and connected.
# (Release 45c46252 could not: it looked the interface up once, through an `awk` that was on no
# PATH, and reported "no WiFi interface is present" on hardware whose radio worked.)
#
# Three boots: (1) everything passes over WiFi, (2) a prediction the boot does not meet is a PCR
# policy mismatch and the result is a failure, (3) a self-test that never gets to run is ended by the
# stage-2 deadline, which records a failed result and resets the VM by itself.
#
# The production waits and the 240 s hard bound are kept, so boot 3 takes four minutes.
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
      # The production self-test command line (mode, panic=10, hardware-watchdog timeout).
      selftestParams = pkgs.writeText "nixrescue-selftest-param"
        "${lib.concatStringsSep " " (import ../lib/selftest-kernel-params.nix)}\n";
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
          # an earlier real-hardware failure. The boot measures the real ready value, so the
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
        # The production bounds (timeoutSec 240, 30 s waits); only the WiFi waits are wider for a
        # loaded build host.
        selftest = {
          wifi = {
            enable = true;
            ssid = "nixrescue-test";
            credentialName = "nixrescue-wifi";
            credentialDir = "/EFI/nixrescue/wifi";
            interfaceWaitSec = 90;
            connectTimeoutSec = 60;
          };
        };
      };

      environment.systemPackages = [ pkgs.systemd ];

      # NetworkManager is the rescue's network stack. No wired NIC exists (below): the only way to
      # a global address is the WiFi the self-test brings up. The access point radio is not
      # NetworkManager's (mac80211_hwsim gives radio N the address 02:00:00:00:0N:00).
      networking.networkmanager.enable = true;
      networking.networkmanager.unmanaged = [ "mac:02:00:00:00:01:00" ];
      # nixpkgs' qemu-vm.nix turns wpa_supplicant off ("Wireless won't work in the VM", mkVMOverride
      # = priority 10). Here it does: put back what NetworkManager's module enables on real
      # hardware (a D-Bus controlled wpa_supplicant), or NetworkManager cannot activate one.
      networking.wireless.enable = lib.mkOverride 9 true;
      networking.useDHCP = lib.mkForce false;
      virtualisation.vlans = lib.mkForce [ ];
      virtualisation.qemu.networkingOptions = lib.mkForce [ "-nic none" ];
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
      # missing boot-phase measurements went unseen until real hardware.
      virtualisation.efi.OVMF = pkgs.OVMFFull.fd;
      # A guest reset ENDS the VM: that is how this test proves the self-test rebooted.
      # An i6300esb hardware watchdog: the self-test command line's systemd.watchdog_sec must arm
      # it once its driver loads (after PID 1 started), the way the Intel TCO arms on a laptop.
      virtualisation.qemu.options = [ "-no-reboot" "-device" "i6300esb" ];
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
          # The test access point uses the same passphrase (test-only; /run, 0600).
          install -m 0600 /dev/null /run/test-hostapd.conf
          printf 'driver=nl80211\nssid=nixrescue-test\nhw_mode=g\nchannel=6\nwpa=2\nwpa_key_mgmt=WPA-PSK\nrsn_pairwise=CCMP\nwpa_passphrase=%s\n' \
            "$(cat /run/test-wifi.psk)" > /run/test-hostapd.conf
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

      # The radios appear late: 8 s after the credential was sealed, i.e. after the self-test has
      # started. Radio 1 becomes the access point (hostapd + DHCP on 192.168.77.0/24) in a network
      # namespace of its own, so its address is invisible to the self-test's network check (the
      # radios still share hwsim's medium: their netgroup is fixed when they are created).
      systemd.services.nixrescue-test-late-radio = {
        description = "test: WiFi radios that appear after the self-test started, one of them an access point";
        wantedBy = [ "multi-user.target" ];
        after = [ "nixrescue-test-wifi-seal.service" ];
        unitConfig.ConditionKernelCommandLine = "nixrescue.selftest";
        path = [ pkgs.kmod pkgs.iproute2 pkgs.iw pkgs.hostapd pkgs.dnsmasq pkgs.coreutils ];
        serviceConfig.Type = "simple";
        script = ''
          set -euo pipefail
          sleep 8
          modprobe mac80211_hwsim radios=2
          ap=""
          for _ in $(seq 1 100); do
            for d in /sys/class/net/*; do
              [ "$(cat "$d/address" 2>/dev/null)" = 02:00:00:00:01:00 ] && ap="''${d##*/}"
            done
            [ -n "$ap" ] && break
            sleep 0.2
          done
          [ -n "$ap" ]
          phy="$(basename "$(readlink -f "/sys/class/net/$ap/phy80211")")"
          ip netns add testap
          iw phy "$phy" set netns name testap
          ip netns exec testap ip link set lo up
          ip netns exec testap ip link set "$ap" up
          ip netns exec testap ip addr add 192.168.77.1/24 dev "$ap"
          ip netns exec testap dnsmasq --conf-file=/dev/null --user=root --port=0 --interface="$ap" --bind-interfaces \
            --dhcp-range=192.168.77.10,192.168.77.50,255.255.255.0,1h \
            --dhcp-leasefile=/run/test-dnsmasq.leases --pid-file=/run/test-dnsmasq.pid
          printf 'interface=%s\n' "$ap" | cat - /run/test-hostapd.conf > /run/test-hostapd-ap.conf
          exec ip netns exec testap hostapd /run/test-hostapd-ap.conf
        '';
      };

      # Boot 3 only (a marker the host puts on the ESP): the self-test is held before it starts, so
      # nothing but the stage-2 deadline can end this boot.
      systemd.services.nixrescue-test-hold-selftest = {
        description = "test: hold the self-test when the ESP carries the hold marker";
        wantedBy = [ "multi-user.target" ];
        before = [ "nixrescue-selftest.service" ];
        after = [ "nixrescue-test-wifi-seal.service" ];
        unitConfig.ConditionKernelCommandLine = "nixrescue.selftest";
        path = [ pkgs.util-linux pkgs.coreutils ];
        serviceConfig = {
          Type = "oneshot";
          TimeoutStartSec = "infinity";
        };
        script = ''
          mkdir -p /run/test-hold-esp
          mount -o ro /dev/vda1 /run/test-hold-esp
          held=no
          [ -e /run/test-hold-esp/EFI/nixrescue/test-hold-selftest ] && held=yes
          umount /run/test-hold-esp
          if [ "$held" = yes ]; then
            echo "test: holding the self-test; only the deadline can end this boot" > /dev/console
            exec sleep infinity
          fi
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
      import re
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
      # The credential sealed to the host-computed policy unseals under the real measurement, the
      # late radio is waited for, NetworkManager connects to the test access point, and the only
      # global address in this NIC-less VM is the one its DHCP handed out.
      for name in ("tools", "slot_resolution", "ram_copy", "drivers", "block_devices", "wifi_credential",
                   "wifi_interface", "wifi_connect", "network", "sshd", "esp_write", "completed"):
          assert name in data["checks"], (name, data)
          assert data["checks"][name]["ok"] is True, (name, data)
          assert isinstance(data["checks"][name]["ms"], int), (name, data)
      assert "unsealed ESP:" in data["checks"]["wifi_credential"]["detail"], data
      # A DHCP lease from the access point's range, on the station (the AP itself is in another
      # network namespace).
      assert re.search(r"inet 192\.168\.77\.([1-4][0-9]|50)/24", data["checks"]["network"]["detail"]), data
      # The radio appeared about 8 s after the seal: the self-test waited for it.
      assert data["checks"]["wifi_interface"]["ms"] >= 1000, data
      assert data["passed"] is True, data
      assert data["duration_ms"] >= 0, data
      # The kernel release is recorded; hwsim loads no firmware, so that field is present but empty.
      assert data["kernel"] != "" and "wifi_firmware" in data, data
      print("self-test JSON verified on the host:", json.dumps(data)[:1200])

      def esp_text(path):
          got = subprocess.run(["${pkgs.mtools}/bin/mtype", "-i", f"{disk}@@{esp_offset}", path],
                               capture_output=True, text=True)
          assert got.returncode == 0, f"{path} is not on the ESP: {got.stderr}"
          return got.stdout

      log = esp_text(f"::EFI/nixrescue/selftest/{digest}.log")
      assert "nixrescue-selftest evidence: release=" + digest in log, log[:500]
      assert "reason=finished passed=true" in log, log[:500]
      assert "panic=10" in log, log[:800]
      # PID 1 armed the hardware watchdog that appeared after it started.
      assert "Watchdog running with a hardware timeout" in log, [l for l in log.splitlines() if "atchdog" in l]
      print("boot log on the ESP:", len(log), "bytes")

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
          # The radio is still found; with no credential there is no connection and, in this
          # NIC-less VM, no network, and the reason is named.
          assert data["checks"]["wifi_interface"]["ok"] is True, data
          assert "wifi_connect" not in data["checks"], data
          assert data["checks"]["network"]["ok"] is False, data
          assert "pcr-policy-mismatch" in data["checks"]["network"]["detail"], data
          assert data["checks"]["completed"]["ok"] is True, data
          assert data["passed"] is False, data

      with subtest("a self-test that never runs is ended by the stage-2 deadline with a failed result"):
          marker = os.path.join(tmp_dir, "test-hold-selftest")
          open(marker, "w").write("hold\n")
          subprocess.run(["${pkgs.mtools}/bin/mcopy", "-o", "-i", f"{disk}@@{esp_offset}", marker,
                          "::EFI/nixrescue/test-hold-selftest"], check=True)
          machine.start()
          # No human: the deadline (240 s after boot) records and resets; -no-reboot ends the VM.
          machine.wait_for_shutdown()
          data = json.loads(esp_text(f"::EFI/nixrescue/selftest/{digest}.json"))
          print("third boot result:", json.dumps(data)[:800])
          assert data["release"] == digest, data
          assert data["passed"] is False, data
          assert data["checks"]["completed"]["ok"] is False, data
          assert "hard deadline 240s" in data["checks"]["completed"]["detail"], data
          log = esp_text(f"::EFI/nixrescue/selftest/{digest}.log")
          assert "reason=hard deadline 240s" in log, log[:500]
    '';
}
