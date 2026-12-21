# lib/mkUsbImage.nix
# SPDX-License-Identifier: MIT
#
# A bootable raw USB image of a nixrescue release: a GPT disk with a FAT ESP
# holding systemd-boot as the removable-media default
# (`EFI/BOOT/BOOTX64.EFI`) and the release UKI as its entry
# (`EFI/Linux/nixrescue.efi`), plus one slot partition holding the release's
# raw squashfs image. The UKI authenticates the image by size and SHA-256 on
# its own command line and looks the slot up by partition label (see
# modules/overlay-store.nix), so no per-stick state exists: `dd` the image to
# an empty stick and boot it from the firmware menu.
#
# The slot size is a real gate, not a comment: an image that exceeds
# `slotMiB` fails this derivation instead of being written to a stick that
# cannot hold it.
#
# The UKI is copied unsigned: boot it where Secure Boot is off, or sign it
# first. Signing and ESP-pointer publication stay with the
# reconciler/consumer (`lib.mkReconciler`); this builder only lays out bytes.
#
# `release` is a release bundle directory (the `bundle` output of
# `lib.mkRelease`, carrying `image` and `uki.efi`), or the whole `mkRelease`
# attrset, whose `bundle` is then used.
{ pkgs, release, slotLabel ? "nixrescue-a", slotMiB ? 1024, espMiB ? 128 }:

assert slotMiB > 0;
assert espMiB > 0;
assert slotLabel != "";

let
  # The builder script with the release path as a shell variable, so the
  # check can run the exact same script against a fake release (and a fake
  # slot size) through the runCommand environment. `pkgs.runCommand` exposes
  # every attribute of its second argument as an environment variable, so
  # `releasePath` below is the derivation's own variable, not a store path
  # baked into the script text. The slot/ESP sizes and the label ARE baked
  # in: they are the build's geometry, and the check's negative case rebuilds
  # the script with a 1 MiB slot from this same text.
  script = ''
    set -eu
    mib=1048576
    esp_mib=${toString espMiB}
    image_size=$(stat -L -c %s "$releasePath/image")
    slot_bytes=$(( ${toString slotMiB} * mib ))
    if [ "$image_size" -gt "$slot_bytes" ]; then
      echo "nixrescue-usb: the release image is $(( image_size / mib )) MiB, over the ${toString slotMiB} MiB slot by ~$(( (image_size - slot_bytes) / mib )) MiB" >&2
      exit 1
    fi
    echo "nixrescue-usb: release image $(( image_size / mib )) MiB, ~$(( (slot_bytes - image_size) / mib )) MiB under the ${toString slotMiB} MiB slot" >&2
    slot_mib=$(( (image_size + mib - 1) / mib + 1 ))
    total_mib=$(( 1 + esp_mib + slot_mib + 1 ))
    truncate -s ''${total_mib}M disk.img

    # partitions (sector size 512): ESP at 1 MiB, the slot behind it
    esp_start=2048
    esp_sectors=$(( esp_mib * 2048 ))
    slot_start=$(( esp_start + esp_sectors ))
    slot_sectors=$(( slot_mib * 2048 ))
    sfdisk --quiet disk.img <<EOF
    label: gpt
    unit: sectors
    start=$esp_start, size=$esp_sectors, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, name=ESP
    start=$slot_start, size=$slot_sectors, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name=${slotLabel}
    EOF

    # The ESP label is NIXRESCUE: the generic stick label the slot wrapper's
    # ESP-profile import, the boot diagnosis and the debug capture look for
    # (see lib/mkSlotRescue.nix). It marks the stick's own ESP, never an
    # internal disk's.
    truncate -s ''${esp_mib}M esp.img
    mkfs.vfat -F 32 -n NIXRESCUE esp.img >/dev/null
    # The firmware starts systemd-boot, and systemd-boot starts the UKI. Never
    # the UKI directly: firmware boot menus hand the started image binary
    # "optional data" as load options, and with Secure Boot off systemd-stub
    # takes load options as the kernel command line INSTEAD of its embedded
    # one -- the rescue then boots with a garbage command line, no init=, no
    # image digest, and the slot resolver refuses. systemd-boot ignores the
    # firmware's load options and starts a type #2 entry with none, so the
    # UKI's own, authenticated command line is used.
    # `editor yes`: this stick is booted where Secure Boot is off (or with a
    # UKI the consumer has signed), so an editable command line is one more
    # way in for a human at the console, not a hole.
    mmd -i esp.img ::EFI ::EFI/BOOT ::EFI/Linux ::loader
    mcopy -i esp.img ${pkgs.systemd}/lib/systemd/boot/efi/systemd-bootx64.efi ::EFI/BOOT/BOOTX64.EFI
    mcopy -i esp.img "$releasePath/uki.efi" ::EFI/Linux/nixrescue.efi
    printf 'timeout 3\ndefault nixrescue.efi\neditor yes\nconsole-mode keep\n' > loader.conf
    mcopy -i esp.img loader.conf ::loader/loader.conf
    # The DEBUG entry: the same UKI with its own command line (read from the
    # UKI's .cmdline section, so the init= path and the image digest stay
    # exactly the authenticated ones) plus `nixrescue.debug` and verbose
    # logging. A type #1 entry's options replace the embedded command line,
    # which is why the whole line is repeated here.
    objcopy -O binary --only-section=.cmdline "$releasePath/uki.efi" cmdline.bin
    cmdline=$(tr -d '\000\n' < cmdline.bin)
    case "$cmdline" in *init=/nix/store/*nixrescue.imageSha256=*) ;; *) echo "nixrescue-usb: cannot read the UKI command line" >&2; exit 1 ;; esac
    mmd -i esp.img ::loader/entries
    printf 'title nixrescue (debug: captures all logs onto this stick)\nefi /EFI/Linux/nixrescue.efi\noptions %s nixrescue.debug systemd.log_level=debug systemd.log_target=journal-or-kmsg loglevel=7\nsort-key zz-debug\n' "$cmdline" > debug.conf
    mcopy -i esp.img debug.conf ::loader/entries/nixrescue-debug.conf

    dd if=esp.img of=disk.img bs=$mib seek=1 conv=notrunc status=none
    dd if="$releasePath/image" of=disk.img bs=$mib seek=$(( 1 + esp_mib )) conv=notrunc status=none
    sfdisk --verify disk.img
    mv disk.img "$out"
  '';
  releasePath =
    if builtins.isAttrs release && release ? bundle then release.bundle else release;
in
pkgs.runCommand "nixrescue-usb.img"
{
  nativeBuildInputs = [ pkgs.util-linux pkgs.dosfstools pkgs.mtools pkgs.coreutils pkgs.binutils ];
  inherit releasePath;
  # The exact builder script, exposed so checks/usb-image.nix can prove the
  # size gate fails for an undersized slot without a second copy of it:
  # the check runs this text with slotMiB rewritten to 1 and asserts the
  # build refuses the oversized image.
  passthru.builderScript = script;
}
  script
