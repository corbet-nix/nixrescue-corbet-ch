# examples/rescue/configuration.nix
#
# THE FIRST REAL, GENERIC `nixosConfigurations.rescue` -- an EXAMPLE, not a host. Per this project's
# own sealed design record, the rescue image is IDENTICAL across every machine it sits in front of:
# identity comes from a vault at boot, never from this image. So nothing here names a hostname, a
# NetBird key, an SSH host key, or any other per-machine fact -- a real consumer's own flake wires
# THIS shape (nixrescue's module, the repair toolchain, curated firmware, the overlay store) plus
# whatever per-host boot-entry signing a boot-arbitration module contributes on top, unchanged
# across every host that substitutes it.
#
# Composed here, each doing exactly what it already does elsewhere in this family (see this
# project's own README, "The two things this repo actually is", and nixfs's own module for its
# half):
#   - `nixrescueModule`         -- this project's own runtime contract (sshd, operator keys, the
#                                  optional GUI pointer, an optional vault). See ../../modules/nixrescue.nix.
#   - `mkSlotRescue`            -- the generic slot wrapper (flake.nix composes it with neutral
#                                  settings: an operator named `operator`, no keys, no bundle,
#                                  no mesh, WiFi self-test off), which itself imports the
#                                  medium-agnostic rescue system and the self-test module.
#                                  A real consumer's values file sets its own. See
#                                  ../../lib/mkSlotRescue.nix.
#   - `nixfsModule`             -- the repair toolchain, pinned from nixpkgs regardless of distro.
#   - `nixosModules.overlayStore` -- the squashfs+tmpfs overlay store arrangement a slot boots into.
#   - curated firmware          -- see ../../lib/firmware.nix; wired in below via `hardware.firmware`.
#   - `rescueGuiPackage`        -- nixscroll's `scroll` package (flake.nix's own `rescueGuiPackage`
#                                  binding); wired in below via `nixrescue.gui.package`.
#
{ lib, pkgs, nixfsLib, curatedFirmware, rescueGuiPackage, ... }:

{
  nixrescue = {
    enable = true;

    # Operator keys, sshd enablement and the headless GUI are forced by the
    # slot wrapper composed in flake.nix (empty keys, sshd off, GUI null in
    # this neutral example), so nothing here restates them: a real consumer
    # passes its own values to the wrapper instead. See
    # ../../lib/mkSlotRescue.nix.

    # THE COMPOSITOR: nixscroll's `scroll` (github:corbet-nix/nixscroll-corbet-ch), through
    # this project's own module-level pointer -- no second option added, per this module's own
    # SCOPE comment ("null means headless-only... a GUI slots in later through this exact same
    # pointer, unchanged"). The pick is nixscroll's own size: 440.9 MiB alone, 513 MiB unioned
    # with a terminal and a partition editor, with zero pipewire/llvm/ffmpeg anywhere in its
    # closure -- the property that matters most for a closure sized to a fixed, small slot.
    #
    # THREADED DIRECTLY, NOT THROUGH nixdesktop, FOR NOW. The three-layer model this family's
    # other desktop consumers use (a compositor repo owns its own config; nixdesktop owns policy
    # plus a platform backend that resolves roles into packages) is the right shape here too --
    # this example fills almost no roles either way, a compositor and a terminal, nothing else --
    # but nixdesktop's currently-published policy profile still hardcodes `compositor = "niri"`
    # with no free-form role and no escape hatch for a compositor with no nixpkgs package (which
    # is exactly scroll's situation). Routing through it today would pull niri itself into this
    # closure just to reach the `terminal` role, undoing the entire point of picking nixscroll for
    # its size. The slot wrapper above forces `nixrescue.gui.package` to `null` (a slot image
    # is a text console), so this example's GUI stays installed but unlaunched: the package is
    # present for the console session below, and the wrapper's forcing is what a headless slot
    # consumer relies on. The moment nixdesktop publishes a compositor-neutral policy (a
    # free-form `compositor` role plus an `extraCompositors`-style escape hatch for its NixOS
    # backend), this becomes:
    #
    #   nixdesktop.desktop = {
    #     enable = true;
    #     compositor = "scroll";
    #     bar = null; notifications = null; fileManager = null; polkitAgent = null; keyring = null;
    #     launcher = null; screenshots = false; xwayland = false; clipboardHistory = false;
    #     idleAndLock = false; portals = false;
    #     # terminal stays at nixdesktop's own default ("foot")
    #   };
    #   nixdesktop.nixosBackend = {
    #     enable = true;
    #     extraCompositors.scroll = [ rescueGuiPackage ];
    #   };
    #
    # and the `environment.systemPackages` line below goes away. See `flake.nix`'s own `nixscroll`/
    # "NOT an input: nixdesktop" comments for the fuller version of this reasoning.
    gui.package = rescueGuiPackage;

    # No vault composed in this generic example -- packing one is nixvault's whole job, kept
    # deliberately apart (see ../../modules/nixrescue.nix's own SCOPE comment). A permanently
    # LAN-only rescue with no cross-host identity to unlock is a legitimate, safe choice on its own.
  };

  # The rescue system itself comes from the slot wrapper composed in
  # flake.nix, with neutral values: the generic example carries no operator
  # keys, no bundle and no mesh -- a real consumer's values file supplies
  # its own through the same wrapper. Composing it here proves a headless
  # example still evaluates with the full system composed.

  # THE SECOND (AND LAST) ROLE THIS EXAMPLE FILLS: a terminal, so scroll's own default config has
  # something to spawn once it's up. `foot` -- CPU-rendered (pixman/cairo, no DRM fd of its own),
  # and this family's own established default terminal choice wherever a role table names one
  # (see nixdesktop's `profiles/desktop.nix`) -- not a fresh pick made here. No bar, no notifier,
  # no file manager, no polkit agent, no audio: every other role this family's policy layer knows
  # about stays unfilled, exactly as a rescue console needs.
  environment.systemPackages = [ pkgs.foot ];

  nixfs = {
    enable = true;
    # Every filesystem the catalogue knows, per nixfs's own README ("For every format at once, use
    # the flake's own list rather than copying one") -- a rescue's whole point is meeting media it
    # has never seen before, so there is no principled way to guess a narrower list here.
    filesystems = nixfsLib.allFilesystems;
    tools.throughput.enable = false; # fio drags in python3 at ~134 MiB -- a rescue booted to
    # recover a disk has no use for drive-throughput benchmarking, only pv's progress display
    # (which stays on, since it lives in a different tool group).
  };

  # sshd stays off in the cloneable example. A real headless device class may opt in, but the
  # module then accepts only the per-device TPM-sealed host-key credential systemd-stub loaded
  # from that machine's ESP; the shared image never carries or invents a private identity.

  # ── Firmware: curated, not the whole redistributable set ─────────────────────────────────────
  # See ../../lib/firmware.nix for the reviewable subtree list and the two traps its own header
  # documents. `false` here is load-bearing: leaving `enableRedistributableFirmware` at its default
  # would hand the kernel the ENTIRE upstream package regardless of what `hardware.firmware` also
  # names, since both accumulate into the same option.
  hardware.enableRedistributableFirmware = false;
  hardware.firmware = [ curatedFirmware ];
  # cfg80211's regulatory database (a few KiB). Without it the kernel falls back to the world
  # domain and every WiFi channel the firmware's own location data has not opened is passive-scan.
  hardware.wirelessRegulatoryDatabase = true;

  # No bootloader here -- registering an ESP entry is a boot-arbitration module's domain, never
  # this project's (see ../../modules/nixrescue.nix's own SCOPE comment). The exported
  # `nixosModules.overlayStore`
  # already supplies this configuration's actual root filesystem.
  boot.loader.grub.enable = false;

  # Every byte this closure does not need is a byte closer to overflowing a small, fixed slot --
  # and a rescue console has no reader for a man page anyway.
  documentation.enable = false;
  documentation.nixos.enable = false;

  system.stateVersion = lib.trivial.release;
}
