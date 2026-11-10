# Build the immutable object a delivery manifest names for the nixrescue boot role.
#
# The raw squashfs and UKI are one release even though they are written to different media. The
# caller builds the UKI through `mkUki` only after this function has hashed the image, so the UKI's
# signed command line cryptographically binds the external bytes it is allowed to mount.
#
# selfTest = true additionally builds ONE second UKI from the same toplevel and the same image
# binding, with `nixrescue.selftest` (plus `panic=10` and a watchdog timeout, see
# lib/selftest-kernel-params.nix) appended to its embedded command line. That is the only way to
# enter the self-test under Secure Boot: systemd-stub ignores a boot-loader-supplied command line
# when Secure Boot is on, so the option must be INSIDE the signed UKI. A boot-loader type #1 entry
# with `options ... nixrescue.selftest` is enough only on machines without Secure Boot. The self-test
# UKI lives in the same release bundle as `uki.efi` and is signed by the reconciler exactly like it.
{ pkgs
, toplevel
, mkUki
, name ? "nixrescue"
, compressionLevel ? 22
, selfTest ? false
}:

let
  lib = pkgs.lib;

  image = pkgs.callPackage (pkgs.path + "/nixos/lib/make-squashfs.nix") {
    fileName = "${name}.squashfs";
    storeContents = [ toplevel ];
    comp = "zstd -Xcompression-level ${toString compressionLevel}";
  };

  initPath = "${toplevel}/init";
  imageMetadata = pkgs.runCommand "${name}-image-metadata" { } ''
    set -euo pipefail
    mkdir -p "$out"
    image_hash=$(sha256sum ${image} | cut -d' ' -f1)
    image_size=$(stat -c%s ${image})
    printf '%s\n' "$image_hash" > "$out/image-sha256"
    printf '%s\n' "$image_size" > "$out/image-size"
    printf 'nixrescue.imageSha256=%s nixrescue.imageSize=%s\n' \
      "$image_hash" "$image_size" > "$out/kernel-params"
  '';
  uki = mkUki {
    inherit image imageMetadata initPath toplevel;
    kernelParamFile = "${imageMetadata}/kernel-params";
  };

  # The self-test UKI: same toplevel, same authenticated image binding, plus the self-test's own
  # kernel options (lib/selftest-kernel-params.nix: the mode, and a panic or a lockup resets the
  # machine instead of holding it). mkUki's own contract takes ONE kernel-parameter file, so the
  # extended command line is one file.
  selfTestKernelParams = pkgs.runCommand "${name}-selftest-kernel-params" { } ''
    set -euo pipefail
    cat ${imageMetadata}/kernel-params > "$out"
    printf '%s\n' ${lib.escapeShellArg (lib.concatStringsSep " " (import ./selftest-kernel-params.nix))} >> "$out"
  '';
  ukiSelfTest = mkUki {
    inherit image imageMetadata initPath toplevel;
    kernelParamFile = "${selfTestKernelParams}";
  };

  verifyCmdline = label: ukiDrv: expectedExtra: pkgs.runCommand "${name}-${label}-cmdline-check" {
    nativeBuildInputs = [ pkgs.binutils ];
  } ''
    set -euo pipefail
    test "$(head -c2 ${ukiDrv})" = MZ
    objcopy --dump-section .cmdline=cmdline ${ukiDrv} discarded-uki
    cmdline_text="$(tr -d '\000' < cmdline)"
    image_hash="$(cat ${imageMetadata}/image-sha256)"
    image_size="$(cat ${imageMetadata}/image-size)"
    case " $cmdline_text " in
      *" nixrescue.imageSha256=$image_hash "*) ;;
      *) echo "mkRelease: ${label} UKI does not authenticate the rescue image digest" >&2; exit 1 ;;
    esac
    case " $cmdline_text " in
      *" nixrescue.imageSize=$image_size "*) ;;
      *) echo "mkRelease: ${label} UKI does not authenticate the rescue image byte length" >&2; exit 1 ;;
    esac
    ${lib.optionalString (expectedExtra != null) ''
      case " $cmdline_text " in
        *" ${expectedExtra} "*) ;;
        *) echo "mkRelease: ${label} UKI lacks the ${expectedExtra} kernel option" >&2; exit 1 ;;
      esac
    ''}
    touch "$out"
  '';

  cmdlineCheck = verifyCmdline "uki" uki null;
  selfTestCmdlineCheck = lib.optional (selfTest) (verifyCmdline "selftest" ukiSelfTest "nixrescue.selftest");

  bundle = pkgs.runCommand "${name}-release" { } ''
    set -euo pipefail
    mkdir -p "$out"
    ln -s ${image} "$out/image"
    ln -s ${uki} "$out/uki.efi"
    ln -s ${imageMetadata}/image-sha256 "$out/image-sha256"
    ln -s ${imageMetadata}/image-size "$out/image-size"
    ${lib.optionalString selfTest ''
      ln -s ${ukiSelfTest} "$out/uki-selftest.efi"
      ${lib.concatMapStringsSep "\n" (c: "test -e ${c}") selfTestCmdlineCheck}
    ''}
    printf '%s\n' ${lib.escapeShellArg initPath} > "$out/init-path"
    printf '%s\n' ${lib.escapeShellArg (toString toplevel)} > "$out/toplevel-path"
    # Force the plain UKI's command-line gate even when nothing else reads it.
    test -e ${cmdlineCheck}
  '';
in
{
  inherit bundle image imageMetadata initPath toplevel uki;
  ukiSelfTest = if selfTest then ukiSelfTest else null;
}
