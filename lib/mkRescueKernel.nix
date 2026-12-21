# lib/mkRescueKernel.nix
# SPDX-License-Identifier: MIT
#
# The rescue kernel/ZFS pairing, as a module: `mkRescueKernel` sets
# `boot.kernelPackages` and `boot.zfs.package` from the consumer's
# arguments and guards the pairing with eval assertions, so a kernel
# that is too old, or a ZFS userland that does not match the kernel
# module the kernel set selects, fails evaluation instead of building
# a rescue that cannot open a pool.
#
# Every fleet fact is an argument: `rescueKernelPackages` (the
# consumer's kernel package set, e.g. a distro kernel vended by the
# consumer's own values), `rescueZfsPackage` (the ZFS userland package
# built for that kernel) and `minKernelVersion` (the oldest kernel the
# rescue supports; there is no default -- the floor is a consumer
# policy decision, never a value baked into this repo). Assertion
# messages name the versions involved and no host, fleet or site.
#
# The four guards:
#   1. the kernel is at least `minKernelVersion`;
#   2. the ZFS userland version matches the kernel-module package the
#      kernel set selects for it (`kernelModuleAttribute`); a set that
#      does not provide that attribute fails here with the attribute
#      name in the message;
#   3. `boot.zfs.package` is the same package the consumer passed
#      (nothing downstream may silently substitute another ZFS);
#   4. `boot.kernelPackages` is the set the consumer passed, so its
#      kernel's version is the version guard 1 judged.
{ rescueKernelPackages
, rescueZfsPackage
, minKernelVersion
,
}:

{ config, lib, ... }:

let
  kernelVersion = rescueKernelPackages.kernel.version;
  zfsModuleAttribute = rescueZfsPackage.kernelModuleAttribute or null;
  zfsModulePackage =
    if zfsModuleAttribute != null && rescueKernelPackages ? ${zfsModuleAttribute}
    then rescueKernelPackages.${zfsModuleAttribute}
    else null;
in
{
  boot.kernelPackages = rescueKernelPackages;
  boot.zfs.package = rescueZfsPackage;

  assertions = [
    {
      assertion = lib.versionAtLeast kernelVersion minKernelVersion;
      message = ''
        nixrescue kernel guard: the selected kernel (${kernelVersion}) is
        older than the rescue minimum (${minKernelVersion}). Pass a newer
        kernel set as `rescueKernelPackages` to mkRescueKernel.
      '';
    }
    {
      assertion = zfsModulePackage != null
        && (zfsModulePackage.version or null) == rescueZfsPackage.version;
      message = ''
        nixrescue kernel guard: the ZFS userland (${rescueZfsPackage.version
        or "unknown"}) does not match the kernel module package for the
        selected kernel${
          if zfsModuleAttribute == null
          then ""
          else if zfsModulePackage == null
          then " (the kernel set provides no `${zfsModuleAttribute}` package)"
          else " (kernel module version ${zfsModulePackage.version or "unknown"})"
        }. Pass the ZFS package built for this kernel as `rescueZfsPackage`.
      '';
    }
    {
      assertion = config.boot.zfs.package == rescueZfsPackage;
      message = ''
        nixrescue kernel guard: boot.zfs.package is not the ZFS package
        passed to mkRescueKernel; another module substituted it.
      '';
    }
    {
      assertion = (config.boot.kernelPackages.kernel.version or null) == kernelVersion;
      message = ''
        nixrescue kernel guard: boot.kernelPackages is not the kernel set
        passed to mkRescueKernel; another module substituted it.
      '';
    }
  ];
}
