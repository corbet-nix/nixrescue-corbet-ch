# checks/default.nix
#
# Wires this project's test files into `nix flake check`. The ones that start a machine are
# left out of `checks` by flake.nix (named in `lib.checkSets.on-demand`) and run by hand only:
#   eval-tests.nix          -- rendering-only, no VM, no build beyond the
#                               cheap derivations the module produces.
#   rescue-vm-test.nix      -- a `pkgs.testers.nixosTest` that boots the
#                               rescue's own NixOS configuration DIRECTLY
#                               (no firmware, no ESP, no UKI) and exercises
#                               the boot contract, the nixfs toolchain, the
#                               GUI pointer, and disk recovery end to end.
#                               See that file's
#                               own header for why this exists and what it
#                               deliberately does not cover.
#   rescue-uefi-boot-vm-test.nix -- the OTHER half of "boots": real OVMF
#                               UEFI firmware loads a real UKI from a real
#                               ESP, the initrd resolves which cold-mode
#                               slot to mount from a pointer file (both the
#                               pointer-honoured and the
#                               bad-pointer-falls-back paths), and the
#                               overlay/nix-database mechanism the design
#                               record already verified (see that file's
#                               own header) is proved end to end, not just
#                               rendered.
#   rescue-image-fits-slot.nix -- the real `examples/rescue` release image
#                               fails the BUILD if it would not fit its
#                               declared slot. Only meaningful on
#                               `rescueRelease`'s own system
#                               (x86_64-linux) -- see flake.nix, which
#                               passes `null` on every other system this
#                               project's checks also run on. The adjacent
#                               release-contract output proves that exact
#                               image digest is embedded in the UKI.
#   reconciler-vm-test.nix -- writes and verifies both a real A/B/C GPT
#                               medium and an independent explicit one-slot
#                               GPT medium, including the no-mutation reject
#                               path and repeat idempotence.

{ pkgs, lib, nixpkgs, system, nixrescueModule, rescueSystemModule, overlayStoreModule, selftestModule, nixfsModule, mkUki, mkReconciler, nixtestLib, mkSlotRescue ? null, mkUsbImage ? null, mkRescueKernel ? null, mkRescueIso ? null, mkRescueNetboot ? null, mkVmGate ? null, crashRecorderModule, nixfsFlake ? null, rescueRelease ? null, slotSizeMiB ? 1024 }:

{
  eval-tests = import ./eval-tests.nix {
    inherit pkgs nixpkgs nixrescueModule;
  };

  # The rescue's sshd refuses a host key that was never sealed (real systemd-creds, software TPM, no VM).
  ssh-credential = import ./ssh-credential.nix {
    inherit pkgs nixpkgs nixrescueModule;
  };

  rescue-system = import ./rescue-system.nix {
    inherit pkgs nixpkgs rescueSystemModule;
  };

  # The generic slot wrapper (lib/mkSlotRescue.nix): forced keys/sshd, the
  # headless GUI, the self-test passphrase guard, the ESP-profile import,
  # Thunderbolt ordering and the boot diagnosis; bundle = null composes.
  slot = import ./slot.nix {
    inherit pkgs nixpkgs mkSlotRescue nixrescueModule overlayStoreModule;
  };

  # The kernel/ZFS guards and the ISO/netboot builders
  # (lib/mkRescueKernel.nix, lib/mkRescueIso.nix,
  # lib/mkRescueNetboot.nix) over fake kernel/ZFS fixtures and a stub
  # mkUki/closure module.
  rescue-media = import ./rescue-media.nix {
    inherit pkgs nixpkgs system nixfsFlake rescueSystemModule mkRescueKernel mkRescueIso mkRescueNetboot;
  };

  # The USB image builder (lib/mkUsbImage.nix) on a fake release: GPT
  # partitions and GUIDs, ESP contents, the debug entry, and the slot
  # size gate.
  usb-image = import ./usb-image.nix {
    inherit pkgs lib mkUsbImage;
  };

  # The machine VM gate (lib/vmGate.nix): argument validation and the
  # no-baked-host contract. Does not boot QEMU.
  vm-gate = import ./vm-gate.nix {
    inherit pkgs lib mkVmGate;
  };

  rescue-vm-test = import ./rescue-vm-test.nix {
    inherit pkgs nixpkgs nixrescueModule nixfsModule nixtestLib;
  };

  rescue-uefi-boot-vm-test = import ./rescue-uefi-boot-vm-test.nix {
    inherit pkgs lib nixpkgs nixrescueModule overlayStoreModule mkUki nixtestLib;
  };

  # The slot-choice policy (which slot is written, when the pointer moves) against table fixtures.
  slot-choice = import ./slot-choice.nix { inherit pkgs lib; };

  # Every generated self-test tool (record, arm, maintain, vm) builds and passes shellcheck.
  selftest-tools = import ./selftest-tools.nix { inherit pkgs mkReconciler; };
  # The arm tool against real EFI variables: a consumed self-test one-shot that left no new result
  # is recorded as a failure; a new result, a pending one-shot or an old armed record is not judged.
  selftest-arm-test = import ./selftest-arm-test.nix { inherit pkgs lib mkReconciler; };

  # The B tool consumes its trigger (pending-b) before it can exit on any path, so the host's
  # PathExists= path unit cannot refire on an early exit (which would loop into the start limit).
  selftest-vm-claim = import ./selftest-vm-claim.nix { inherit pkgs mkReconciler; };

  # C, end to end: a real UKI with the self-test option boots, writes its JSON result to the ESP and
  # reboots (QEMU -no-reboot proves the reset; the host reads the JSON back from the disk image).
  selftest-vm-test = import ./selftest-vm-test.nix {
    inherit pkgs lib nixpkgs nixrescueModule overlayStoreModule selftestModule mkUki;
  };

  # The TPM seal/unseal contract of the self-test WiFi credential on swtpm: the signed PCR 11
  # policy works; a signature for a different image, a credential sealed for that image, and a
  # foreign policy key all fail.
  selftest-wifi-seal = import ./selftest-wifi-seal.nix {
    inherit pkgs lib;
  };

  # Building writeShellApplication runs shellcheck over the complete generated actuator.
  # Fake paths are sufficient here: runtime media behavior is covered by the UEFI VM, while
  # this boundary catches quoting and Bash-generation failures before a host can import it.
  reconciler-script = mkReconciler {
    inherit pkgs;
    name = "syntax-check";
    release = pkgs.runCommand "nixrescue-fake-release" { } ''
      mkdir -p "$out"
      touch "$out/image" "$out/uki.efi" "$out/init-path"
    '';
    slots = [
      "/dev/disk/by-partlabel/nixrescue-a"
      "/dev/disk/by-partlabel/nixrescue-b"
      "/dev/disk/by-partlabel/nixrescue-c"
    ];
  };

  reconciler-vm-test = import ./reconciler-vm-test.nix {
    inherit pkgs lib mkReconciler;
  };
} // lib.optionalAttrs (system == "x86_64-linux") {
  # The crash recorder (modules/crash-recorder.nix): off changes nothing, on demands the machine's facts.
  crash-recorder = import ./crash-recorder.nix {
    inherit pkgs nixpkgs crashRecorderModule;
  };

  # Its patched vmcore-dmesg on damaged message buffers: messages of the buffer and nothing else.
  crash-recorder-reader = pkgs.runCommand "nixrescue-crash-recorder-reader" { nativeBuildInputs = [ pkgs.python3 ]; } ''
    python3 -I ${./crash-recorder-reader.py} ${import ../lib/crashRecorderReader.nix pkgs}/bin/vmcore-dmesg | tee $out
  '';
} // lib.optionalAttrs (rescueRelease != null) {
  # Building the bundle proves mkRelease rejects a UKI that does not embed its image digest/size.
  release-contract = rescueRelease.bundle;

  rescue-image-fits-slot = import ./rescue-image-fits-slot.nix {
    inherit pkgs slotSizeMiB;
    image = rescueRelease.image;
  };
}
