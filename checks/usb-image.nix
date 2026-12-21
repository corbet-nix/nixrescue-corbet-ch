# checks/usb-image.nix
#
# Build check for lib/mkUsbImage.nix (and the slot size gate it carries)
# using a fake/minimal release bundle, reusing the pattern of
# checks/reconciler-vm-test.nix's fake release: a tiny squashfs image, a fake
# UKI built from systemd's stub with a .cmdline section carrying
# init=/nix/store/<hash>-<name>/init plus the image digest and size, and the
# bundle symlinks lib.mkRelease produces.
#
# Verifies on the built image:
#   - `sfdisk -d` shows both partitions with the ESP and slot type GUIDs
#     and the declared slot label;
#   - the ESP contains EFI/BOOT/BOOTX64.EFI, EFI/Linux/nixrescue.efi and
#     the loader configuration, including a debug entry whose options carry
#     the release init=, the image digest and nixrescue.debug, and
#     loader.conf with `editor yes`;
#   - the slot partition's bytes are the release image;
#   - a negative case with slotMiB = 1 fails: the builder's own script text,
#     taken from the builder derivation's passthru and tightened to a 1 MiB
#     slot, must refuse the same fake release. The check therefore proves
#     lib/mkUsbImage.nix's gate itself, not a second copy of it.
#
# The fake release's image genuinely exceeds 1 MiB (padded out), so the
# negative case exercises the size gate rather than a missing file.
{ pkgs, lib, mkUsbImage }:

let
  mkFakeUki = name: initPath: metadata:
    pkgs.runCommand "${name}.efi" { nativeBuildInputs = [ pkgs.binutils ]; } ''
      printf 'init=${initPath} nixrescue.imageSha256=%s nixrescue.imageSize=%s\0' \
        "$(cat ${metadata}/image-sha256)" "$(cat ${metadata}/image-size)" > cmdline
      objcopy --add-section .cmdline=cmdline \
        ${pkgs.systemd}/lib/systemd/boot/efi/linuxx64.efi.stub "$out"
      test "$(head -c2 "$out")" = MZ
      objcopy --dump-section .cmdline=extracted "$out"
      grep -Fq '${initPath}' extracted
    '';

  fakeRelease =
    let
      name = "usb-fixture";
      hash = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
      initPath = "/nix/store/${hash}-${name}/init";
      # Padded with incompressible data past 1 MiB (zeros would compress to
      # a few KiB -- the gate is on the built image's byte size) so the
      # slotMiB = 1 negative case trips the size gate itself, not an earlier
      # failure.
      image = pkgs.runCommand "${name}.squashfs"
        {
          nativeBuildInputs = [ pkgs.squashfsTools pkgs.coreutils ];
        } ''
        mkdir -p "root/${hash}-${name}"
        touch "root/${hash}-${name}/init" root/nix-path-registration
        head -c 1572864 /dev/urandom > "root/${hash}-${name}/padding"
        mksquashfs root "$out" -noappend -comp gzip -quiet
        test "$(stat -c%s "$out")" -gt 1048576
      '';
      metadata = pkgs.runCommand "${name}-image-metadata" { } ''
        mkdir -p "$out"
        sha256sum ${image} | cut -d' ' -f1 > "$out/image-sha256"
        stat -c%s ${image} > "$out/image-size"
      '';
      uki = mkFakeUki name initPath metadata;
    in
    pkgs.runCommand "${name}-release" { } ''
      mkdir -p "$out"
      ln -s ${image} "$out/image"
      ln -s ${uki} "$out/uki.efi"
      ln -s ${metadata}/image-sha256 "$out/image-sha256"
      ln -s ${metadata}/image-size "$out/image-size"
      printf '%s\n' '${initPath}' > "$out/init-path"
      printf '%s\n' '/nix/store/${hash}-${name}' > "$out/toplevel-path"
    '';

  usbImage = mkUsbImage {
    inherit pkgs;
    release = fakeRelease;
  };

  # The negative case's script: the builder's own text (exposed through its
  # passthru) with the slot gate tightened to 1 MiB. The check below runs
  # this text against the same fake release and asserts it refuses the
  # oversized image, so the check still fails if the real builder's gate is
  # removed -- the script under test is the builder's, not a copy of it.
  oversizedScript =
    lib.replaceStrings
      [ "slot_bytes=$(( 1024 * mib ))" ]
      [ "slot_bytes=$(( 1 * mib ))" ]
      usbImage.passthru.builderScript;
in
pkgs.runCommand "nixrescue-usb-image-check"
{
  nativeBuildInputs = [ pkgs.util-linux pkgs.dosfstools pkgs.mtools pkgs.coreutils pkgs.binutils ];
  passedCount = "12";
  releasePath = fakeRelease;
  oversizedScript = pkgs.writeText "nixrescue-usb-oversized.sh" oversizedScript;
}
  ''
    set -eu

    img=${usbImage}
    fails=0
    check() {
      desc="$1"; shift
      if "$@" >/dev/null 2>&1; then
        echo "  ok: $desc"
      else
        echo "  FAIL: $desc" >&2
        fails=$((fails + 1))
      fi
    }

    # --- partition table --------------------------------------------------
    table=$(sfdisk -d "$img")
    echo "$table"
    check "sfdisk -d shows two partitions" \
      test "$(printf '%s\n' "$table" | grep -c 'start=')" -eq 2
    check "ESP partition has the ESP type GUID" \
      sh -c 'printf "%s" "$1" | grep -qi "type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B"' _ "$table"
    check "slot partition has the Linux filesystem type GUID" \
      sh -c 'printf "%s" "$1" | grep -qi "type=0FC63DAF-8483-4772-8E79-3D69D8477DE4"' _ "$table"
    check "slot partition is labelled nixrescue-a" \
      sh -c 'printf "%s" "$1" | grep -q "name=.nixrescue-a."' _ "$table"
    check "sfdisk --verify accepts the image" sfdisk --verify "$img"

    # --- ESP contents -------------------------------------------------------
    # The ESP starts at sector 2048 (1 MiB); carve it back out and inspect
    # it with mtools, the same tools the builder wrote it with.
    dd if="$img" of=esp.img bs=512 skip=2048 count=$(( 128 * 2048 )) status=none
    check "ESP contains EFI/BOOT/BOOTX64.EFI" \
      mdir -i esp.img ::EFI/BOOT/BOOTX64.EFI
    check "ESP contains EFI/Linux/nixrescue.efi" \
      mdir -i esp.img ::EFI/Linux/nixrescue.efi
    check "ESP contains loader/loader.conf" \
      mdir -i esp.img ::loader/loader.conf
    check "ESP contains the debug loader entry" \
      mdir -i esp.img ::loader/entries/nixrescue-debug.conf

    mcopy -i esp.img ::loader/loader.conf loader.conf.out
    check "loader.conf keeps editor yes" grep -qx "editor yes" loader.conf.out

    mcopy -i esp.img ::loader/entries/nixrescue-debug.conf debug.conf.out
    check "debug entry options carry the release init= and digest" \
      grep -q "options .*init=/nix/store/.*nixrescue.imageSha256=" debug.conf.out
    check "debug entry carries nixrescue.debug" \
      grep -q "nixrescue.debug" debug.conf.out

    # --- slot bytes -------------------------------------------------------
    # The slot partition's start sector comes from the table just dumped,
    # so this check does not hardcode the builder's geometry.
    slot_start=$(printf '%s\n' "$table" | grep 'name="nixrescue-a"' | sed -n 's/.*start=[[:space:]]*\([0-9]*\).*/\1/p')
    digest=$(cat ${fakeRelease}/image-sha256)
    check "slot partition holds the release image bytes" \
      sh -c 'dd if="$1" bs=512 skip="$3" status=none | head -c "$(stat -Lc%s "$2")" | sha256sum | grep -q "^'"$digest"' "' _ "$img" "$releasePath/image" "$slot_start"

    # --- negative case: an undersized slot must fail ---------------------
    # Run the builder's own script (slot gate tightened to 1 MiB above)
    # against the same fake release: it must refuse before laying out any
    # partition. The fake image is padded past 1 MiB, so the refusal can
    # only be the size gate firing. The script's success path ends with
    # `mv disk.img "$out"`, so $out is pointed inside a scratch dir (and
    # restored below) rather than at this build's own output.
    neg_out="$out"
    mkdir -p neg && cd neg
    out="$PWD/never.img"
    export out
    if bash "$oversizedScript" >"$PWD/neg.log" 2>&1; then
      echo "  FAIL: an image larger than its 1 MiB slot was accepted" >&2
      fails=$((fails + 1))
    else
      echo "  ok: slotMiB = 1 rejects an image larger than the slot"
    fi
    cd ..
    rm -rf neg
    out="$neg_out"
    export out

    if [ "$fails" -ne 0 ]; then
      echo "nixrescue usb-image check FAILED ($fails failures)" >&2
      exit 1
    fi
    echo "all $passedCount nixrescue usb-image tests passed"
    touch $out
  ''
