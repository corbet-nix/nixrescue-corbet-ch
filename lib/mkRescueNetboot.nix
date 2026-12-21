# lib/mkRescueNetboot.nix
# SPDX-License-Identifier: MIT
#
# A netboot UKI of the rescue system: nixpkgs' netboot module builds
# the squashfs store inside its netboot ramdisk
# (`config.system.build.netbootRamdisk`), and the UKI that carries it
# is built by the *consumer's* `mkUki` (nixboot's slice-02 builder,
# which accepts a custom `initrd` and `osReleaseText`) with that
# ramdisk as its initrd. How the store gets discovered at boot -- the
# stage-1 closure-discovery unit -- is likewise not re-implemented
# here: it is the `netbootClosureModule` argument (nixboot's generic
# netboot closure module). This builder only composes them; it copies
# no `ukify` invocation and no closure unit from the infra original.
#
# `mkUki` and `netbootClosureModule` are required arguments with no
# default that reaches a private host: passing `null` (or omitting
# them) fails at builder-call time with a message naming the nixboot
# deployer to source them from. If nixboot's slice 02 has not landed
# yet, wire against its documented shape -- `mkUki { pkgs, name,
# toplevel, initrd, osReleaseText, kernelParamFiles ? }` and a module
# that defines the closure-discovery unit -- and the composition
# below needs no change when it lands.
#
# `mkRescueNetboot` returns a full `nixpkgs.lib.nixosSystem` result
# whose configuration additionally derives `system.build.netbootUki`
# (via the injected `mkUki`) and keeps nixpkgs' `netbootIpxeScript` /
# `kexecTree` outputs. The store squashfs keeps nixpkgs' zstd-19
# ceiling. Every other fleet fact is an argument, as in
# `lib/mkRescueIso.nix`.
{ nixpkgs
, system
, nixfs
, nixfsLib
, rescueSystemModule
, rescueKernel
, mkUki
, netbootClosureModule
, name ? "nixrescue-netboot"
, extraModules ? [ ]
}:

# Non-null, with a message naming the source deployer, so a consumer
# that has not wired nixboot gets a pointer instead of a type error
# deep inside the module system.
assert mkUki != null || throw "mkRescueNetboot: `mkUki` is required; pass nixboot's UKI builder (nixboot.lib.mkUki) from the nixboot deployer.";
assert netbootClosureModule != null || throw "mkRescueNetboot: `netbootClosureModule` is required; pass nixboot's netboot closure module from the nixboot deployer.";

nixpkgs.lib.nixosSystem {
  inherit system;
  specialArgs = { inherit nixfsLib; };
  modules = [
    (nixpkgs + "/nixos/modules/installer/netboot/netboot-minimal.nix")
    rescueSystemModule
    nixfs.nixosModules.default
    rescueKernel
    netbootClosureModule
    ({ config, pkgs, ... }:

      {
        netboot.squashfsCompression = "zstd -Xcompression-level 19";

        boot.loader.timeout = nixpkgs.lib.mkForce 5;

        system.build.netbootUki = mkUki {
          inherit pkgs name;
          toplevel = config.system.build.toplevel;
          initrd = "${config.system.build.netbootRamdisk}/initrd";
          osReleaseText = ''
            ID=nixrescue
            NAME="nixrescue netboot"
            PRETTY_NAME="nixrescue netboot"
            VARIANT="netboot"
            VARIANT_ID=netboot
          '';
        };
      })
  ] ++ extraModules;
}
