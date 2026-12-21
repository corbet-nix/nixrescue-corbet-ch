# lib/mkRescueIso.nix
# SPDX-License-Identifier: MIT
#
# A hybrid live ISO of the rescue system: nixpkgs' `iso-image.nix`
# over the minimal installation profile, with the medium-agnostic
# rescue system (`modules/rescue-system.nix`), the consumer's repair
# toolchain module and the guarded kernel module composed in. The
# image is EFI- and USB-bootable, its store is squashed at the
# strongest zstd level, and the `copytoram` entry is the default boot
# entry (nixpkgs' own copytoram submenu entry carries the `copytoram`
# kernel parameter; the forced timeout keeps the menu short on a
# bench).
#
# `mkRescueIso` returns a full `nixpkgs.lib.nixosSystem` result: the
# ISO derivation is `config.system.build.isoImage` of the returned
# configuration. Every fleet fact is an argument: `nixpkgs`, `system`,
# the toolchain flake (`nixfs`) and its lib (`nixfsLib`), the rescue
# system module, the kernel module (`rescueKernel`, typically
# `lib.mkRescueKernel { ... }`), and the neutral `volumeID`/`baseName`
# labels (defaults `RESCUE`/`rescue`). Nothing here needs the nixboot
# `mkUki` builder: the ISO boots through nixpkgs' own live-media path,
# so no custom ISO tool is re-implemented.
{ nixpkgs
, system
, nixfs
, nixfsLib
, rescueSystemModule
, rescueKernel
, volumeID ? "RESCUE"
, baseName ? "rescue"
, extraModules ? [ ]
}:

nixpkgs.lib.nixosSystem {
  inherit system;
  specialArgs = { inherit nixfsLib; };
  modules = [
    (nixpkgs + "/nixos/modules/installer/cd-dvd/installation-cd-minimal.nix")
    rescueSystemModule
    nixfs.nixosModules.default
    rescueKernel
    {
      isoImage = {
        inherit volumeID;
        makeEfiBootable = true;
        makeUsbBootable = true;
        squashfsCompression = "zstd -Xcompression-level 19";
        # The rescue is not an installer: the menu label says so.
        prependToMenuLabel = "Rescue ";
        appendToMenuLabel = "";
      };

      # nixpkgs' installation profile names the image after the distro
      # and edition; the rescue's own basename replaces it (the volume
      # ID above is the label stage 1 mounts by, and stays `volumeID`).
      image.baseName = nixpkgs.lib.mkForce baseName;

      # A bench medium: five seconds, then the default (copytoram)
      # entry. Forced so a profile default underneath cannot stretch it.
      boot.loader.timeout = nixpkgs.lib.mkForce 5;

      boot.kernelParams = [ "copytoram" ];
    }
  ] ++ extraModules;
}
