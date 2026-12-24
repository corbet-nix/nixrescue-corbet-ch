{
  description = "The cold-mode rescue layer: a small, self-contained NixOS install on its own medium, materialised onto a cold device in front of any main, verified in CI before it ever ships.";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    # Composes the repair toolchain onto both `checks` own rescue-shaped test configuration AND
    # `examples/rescue` (the real, generic `nixosConfigurations.rescue` this repo now ships) --
    # proving the real inter-repo composition this project's design record assumes, not a stand-in
    # for it. A consumer of nixrescue.nixosModules.default never needs to follow this input
    # themselves; the module takes `pkgs` from whatever evaluation composes it and never
    # references nixfs directly.
    nixfs.url = "git+https://git.corbet.ch/corbet-nix/nixfs-corbet-ch.git";
    nixfs.inputs.nixpkgs.follows = "nixpkgs";

    # Used by `checks` only, to build the second UKI the real UEFI-boot VM
    # test (checks/rescue-uefi-boot-vm-test.nix) places on its synthetic ESP.
    # `nixboot.extraEntries` is the mechanism this project's own design
    # record named as the critical-path dependency for that harness
    # (docs/design.md, experiments/README.md #001) -- it has since landed
    # upstream, which is what makes that test possible at all. Same
    # boundary as nixfs above: a consumer of the runtime module never needs
    # this input. Building a release and reconciling it onto a host are
    # deliberately exposed as plain library functions instead.
    nixboot.url = "git+https://git.corbet.ch/corbet-nix/nixboot-corbet-ch.git";
    nixboot.inputs.nixpkgs.follows = "nixpkgs";

    # `examples/rescue`'s graphical session. Measures small (see
    # examples/rescue/configuration.nix's own comment for the real numbers) with zero
    # pipewire/llvm/ffmpeg in its closure -- the property that made it the pick over anything
    # already in nixpkgs for a closure sized to a fixed slot budget. A consumer of
    # `nixosModules.default` never needs this input either: `nixrescue.gui.package` is a bare
    # package pointer (see modules/nixrescue.nix), and this repo's own module names no compositor
    # -- only the EXAMPLE does, same as nixfs/nixboot above.
    nixscroll.url = "git+https://git.corbet.ch/corbet-nix/nixscroll-corbet-ch.git";
    nixscroll.inputs.nixhost.url = "git+https://git.corbet.ch/corbet-nix/nixhost-corbet-ch.git";
    nixscroll.inputs.cscroll.url = "git+https://git.corbet.ch/corbet-libre/cscroll.git?ref=main";
    nixscroll.inputs.nixpkgs.follows = "nixpkgs";

    # nixtest is a lib-only test fixture, reached only from `checks`.
    # A different CATEGORY of input from nixscroll above: an input rather than a
    # vendored copy, deliberately: a hand-kept copy of nixtest.lib.mkPurityChecks
    # silently stopped matching the original once (it never gained the `factPaths`
    # plain-data proof the real one grew), so a derivation sitting in
    # nixstorage.disks would have passed silently while the check still reported success.
    # One recipe taken as a dependency cannot drift from itself the way a hand-kept
    # copy did.
    nixtest = {
      url = "git+https://git.corbet.ch/corbet-nix/nixtest-corbet-ch.git";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # NOT an input: nixdesktop. The three-layer model this family's other desktop consumers use
    # (a compositor repo owns its own config; nixdesktop owns policy plus a platform backend that
    # resolves roles into packages) is exactly right for a rescue too, in principle -- but at the
    # revision nixdesktop currently publishes, its policy profile still hardcodes
    # `compositor = "niri"` with no free-form role and no escape hatch for a compositor with no
    # nixpkgs package (scroll has none). Routing through it today would mean pulling niri itself
    # into this closure just to reach the `terminal` role, which is precisely the bloat picking
    # nixscroll for its size was meant to avoid. `examples/rescue/configuration.nix` therefore
    # names `nixscroll`'s package and a plain terminal directly for now; the moment nixdesktop
    # publishes a compositor-neutral policy+backend, that becomes the one-line swap the header
    # comment there describes, and this input slots in alongside nixfs/nixboot the same way.
    #
    # NOT an input: system-manager. Unlike nixfs/nixram, nixrescue's own
    # module never runs on a non-NixOS host at all -- the rescue is always
    # real NixOS, regardless of what the main in front of it is (see
    # modules/nixrescue.nix's header). Release reconciliation is a plain
    # function with no module-system dependency either.
  };

  outputs = { self, nixpkgs, nixfs, nixboot, nixscroll, nixtest }:
    let
      lib = nixpkgs.lib;
      supportedSystems = [ "x86_64-linux" "aarch64-linux" ];
      forAllSystems = lib.genAttrs supportedSystems;
      pkgsFor = system: import nixpkgs { inherit system; };

      # examples/rescue is x86_64-linux only -- the one architecture the hosts this project's
      # design record is written against actually run. Nothing about the mechanism is
      # architecture-specific; there is simply nothing aarch64 to point it at yet.
      rescueSystem = "x86_64-linux";

      # See lib/firmware.nix for the reviewable subtree list and the three verified traps its own
      # header documents.
      firmwareLib = import ./lib/firmware.nix { };
      curatedFirmware = firmwareLib.mkCuratedFirmware { pkgs = pkgsFor rescueSystem; };

      # The example's graphical session -- see the `nixscroll` input comment above for why this
      # is threaded straight through rather than routed via nixdesktop today.
      rescueGuiPackage = nixscroll.packages.${rescueSystem}.scroll;

      # A representative slot size for checks/rescue-image-fits-slot.nix below -- illustrative,
      # not a measurement taken off any real medium. A real consumer sizes its own slot to its own
      # medium and passes that value to the same check.
      exampleSlotSizeMiB = 1024;

      allChecks = forAllSystems (system:
        import ./checks {
          pkgs = pkgsFor system;
          inherit lib nixpkgs system;
          nixrescueModule = self.nixosModules.nixrescue;
          rescueSystemModule = self.nixosModules.rescueSystem;
          mkSlotRescue = self.lib.mkSlotRescue;
          mkUsbImage = self.lib.mkUsbImage;
          mkRescueKernel = self.lib.mkRescueKernel;
          mkRescueIso = self.lib.mkRescueIso;
          mkRescueNetboot = self.lib.mkRescueNetboot;
          mkVmGate = self.lib.mkVmGate;
          nixfsFlake = nixfs;
          nixfsModule = nixfs.nixosModules.default;
          mkUki = nixboot.lib.mkUki;
          nixtestLib = nixtest.lib;
          overlayStoreModule = self.nixosModules.overlayStore;
          selftestModule = self.nixosModules.selftest;
          crashRecorderModule = self.nixosModules.crashRecorder;
          mkReconciler = self.lib.mkReconciler;
          # Only meaningful on rescueSystem -- see checks/default.nix's own handling of null.
          rescueRelease =
            if system == rescueSystem
            then
              let
                toplevel = self.nixosConfigurations.rescue.config.system.build.toplevel;
              in
              self.lib.mkRelease {
                pkgs = pkgsFor system;
                inherit toplevel;
                selfTest = true;
                mkUki = { kernelParamFile, ... }: nixboot.lib.mkUki {
                  pkgs = pkgsFor system;
                  name = "nixrescue-example";
                  inherit toplevel;
                  kernelParamFiles = [ kernelParamFile ];
                };
              }
            else null;
          slotSizeMiB = exampleSlotSizeMiB;
        });
    in
    {
      # The rescue's own option surface. Import this into a
      # `nixosConfigurations.<host>-rescue` -- NEVER into a main's own
      # configuration. See
      # modules/nixrescue.nix for the full SCOPE.
      nixosModules.nixrescue = ./modules/nixrescue.nix;
      # The medium-agnostic rescue system (vault unlock, credentials, network, mesh,
      # debug capture) shared by the slot release, the ISO and netboot. Slot machinery
      # (nixrescue.* options, resolver, TPM host-key gate) stays in the modules above.
      nixosModules.rescueSystem = ./modules/rescue-system.nix;
      nixosModules.overlayStore = ./modules/overlay-store.nix;
      # C: the automatic real-hardware self-test (kernel option nixrescue.selftest).
      nixosModules.selftest = ./modules/selftest.nix;
      # Keeps the kernel messages of a panic (option nixrescue.crashRecorder). For the MAIN system,
      # unlike the modules above: it records the panics of the kernel that runs there.
      nixosModules.crashRecorder = ./modules/crash-recorder.nix;
      nixosModules.default = self.nixosModules.nixrescue;

      # Plain release and reconciliation functions keep the content and
      # host-actuation boundaries explicit and backend-neutral.
      lib.mkRelease = import ./lib/mkRelease.nix;
      lib.mkReconciler = import ./lib/mkReconciler.nix;
      # The generic slot wrapper: composes nixosModules.rescueSystem with the
      # slot-only overrides (headless GUI, stick-ESP profile import, the
      # self-test passphrase guard, Thunderbolt ordering, the boot
      # diagnosis) from consumer arguments. See lib/mkSlotRescue.nix.
      lib.mkSlotRescue = import ./lib/mkSlotRescue.nix;
      # A bootable raw USB image of a release: GPT ESP (systemd-boot,
      # removable default) plus one slot partition, with a fail-closed slot
      # size gate. See lib/mkUsbImage.nix.
      lib.mkUsbImage = import ./lib/mkUsbImage.nix;
      # The rescue kernel/ZFS pairing guards: a module setting
      # boot.kernelPackages/boot.zfs.package from the consumer's arguments
      # (kernel set, ZFS package, minimum kernel version -- all required,
      # no fleet values baked in). See lib/mkRescueKernel.nix.
      lib.mkRescueKernel = import ./lib/mkRescueKernel.nix;
      # A hybrid live ISO of the rescue system, and a netboot UKI of it.
      # Both return nixosSystem results and take nixpkgs, the toolchain
      # flake, the rescue-system module and the kernel module as
      # arguments; the netboot builder additionally requires nixboot's
      # mkUki and closure module as arguments (no hard input added for
      # consumers -- see lib/mkRescueIso.nix / lib/mkRescueNetboot.nix).
      lib.mkRescueIso = import ./lib/mkRescueIso.nix;
      lib.mkRescueNetboot = import ./lib/mkRescueNetboot.nix;
      # The machine QEMU/KVM boot gate (B) for a written slot or slot
      # image: boots the destined UKI on a throwaway GPT disk (ESP plus
      # the slot under its PARTLABEL, plus an optional consumer-made
      # vault) and passes only when the ready line for the exact release
      # appears. A consumer passes it as `selfTest.vmTest.command` to
      # lib.mkReconciler; the ready line and the expected kernel are
      # arguments, never baked-in fleet values. See lib/vmGate.nix.
      lib.mkVmGate = import ./lib/vmGate.nix;

      # The firmware curation mechanism, exposed so a consumer can inspect or reuse the subtree
      # list without re-reading the file -- same reason nixfs exposes its own catalogue this way
      # (nixfs's `lib.catalogue`).
      lib.firmware = firmwareLib;

      # THE FIRST REAL, GENERIC nixosConfigurations.rescue -- an example, not a host. See
      # examples/rescue/configuration.nix for why nothing here is per-machine, and
      # docs/design.md for the design this composition implements pieces of.
      # It composes the generic slot wrapper (lib.mkSlotRescue) with neutral
      # arguments -- empty keys, no bundle, no mesh, WiFi self-test off -- so
      # the example stays generic and evaluable; fleet consumers compose
      # their own values through the same wrapper.
      nixosConfigurations.rescue = lib.nixosSystem {
        system = rescueSystem;
        specialArgs = {
          nixfsLib = nixfs.lib;
          inherit curatedFirmware rescueGuiPackage;
        };
        modules = [
          self.nixosModules.nixrescue
          self.nixosModules.overlayStore
          (self.lib.mkSlotRescue {
            adminSshKeys = [ ];
            bundle = null;
            meshPackage = null;
            inherit curatedFirmware;
            operatorUser = "operator";
            # The example carries no keys, so sshd stays off (the module
            # asserts ssh.enable needs a key); a consumer with keys opts in.
            sshEnable = false;
            wifiEnable = false;
          })
          nixfs.nixosModules.default
          ./examples/rescue/configuration.nix
        ];
      };

      # Buildable on its own (`nix build .#curatedFirmware`) so the curated set can be inspected --
      # or its size measured -- without pulling in the rest of the example toplevel.
      packages.${rescueSystem} = {
        curatedFirmware = curatedFirmware;

        # The example gate build (x86_64 only, like the rescue itself):
        # lib/vmGate.nix bakes in the x86_64 OVMF firmware paths, so --
        # matching the example's architecture limit -- only
        # packages.x86_64-linux.vmGate is exported. A consumer on another
        # architecture calls self.lib.mkVmGate with its own pkgs instead.
        vmGate = self.lib.mkVmGate {
          pkgs = pkgsFor rescueSystem;
        };
      };

      # The tests that start a machine. No CI job starts them; a CI run names them as NOT run (.ci/not-run.sh).
      # By hand, on a machine with /dev/kvm: nix build -L .#NAME
      lib.checkSets.on-demand = [
        "rescue-vm-test"
        "rescue-uefi-boot-vm-test"
        "selftest-vm-test"
        "selftest-arm-test"
        "selftest-wifi-seal"
        "reconciler-vm-test"
      ];

      # What `nix flake check` builds, here and in CI: every test except those on demand.
      checks = forAllSystems (system: removeAttrs self.legacyPackages.${system} self.lib.checkSets.on-demand);

      # Every test by its name. Not under `checks`, because `nix flake check` builds all there is; of this output it
      # builds nothing.
      legacyPackages = allChecks;

      formatter = forAllSystems (system: (pkgsFor system).nixpkgs-fmt);
    };
}
