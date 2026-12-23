# The vmcore-dmesg the crash recorder reads the dead kernel's messages with. Stock vmcore-dmesg follows any
# address it finds in that memory; the patch makes it print only what is provably a kernel message.
# A patched build of a third-party tool, kept here until a released package carries the patch.
pkgs:
pkgs.kexec-tools.overrideAttrs (old: {
  patches = (old.patches or [ ]) ++ [ ../modules/crash-recorder-vmcore-dmesg.patch ];
})
