# nixrescue

nixrescue is the cold-mode rescue layer of the nix\* family. It provides:

- a NixOS module for a rescue machine's own `nixosConfigurations.<host>-rescue`
  configuration;
- an initrd module that resolves and authenticates a raw squashfs slot, then
  assembles the squashfs + tmpfs overlay store the rescue boots into;
- a self-test module that runs the installed rescue unattended on real
  hardware;
- two plain library functions, `lib.mkRelease` and `lib.mkReconciler`, that
  build an immutable release and write/reconcile it onto a medium;
- a curated firmware set and an example rescue configuration;
- a crash recorder for the main system, which keeps the kernel messages of a
  panic.

It owns rescue content, slot resolution, reconciliation, and the self-test.
It does not implement transport, activation, or ordering of releases between
hosts; the reconciler is a plain command that another tool can invoke.

## Position in the nix\* family

This repository is one of the public `nix*` repositories, each of which owns
one concern of a NixOS fleet. Its flake inputs are:

| Input | Used for |
| --- | --- |
| `nixpkgs` | packages and the NixOS module system. |
| `nixfs` | repair toolchain, imported by `checks/` and `examples/rescue`. |
| `nixboot` | `mkUki` for the checked example release, the UEFI/self-test checks, and (by argument) the netboot builder. |
| `nixscroll` | `scroll` compositor for `examples/rescue`; pins `nixhost` and `cscroll` as its own inputs. |

No sibling `nix*` repository currently lists `nixrescue` as a flake input.
Nothing in `modules/nixrescue.nix`, `modules/overlay-store.nix`, or
`modules/selftest.nix` takes `nixfs`, `nixboot`, or `nixscroll` as a Nix
input; a consumer of those modules does not need to follow these inputs. The release
functions likewise take the UKI builder as an argument, so `nixboot` is not a
hard dependency of the library.

## Flake outputs

| Output | Content |
| --- | --- |
| `nixosModules.default` | alias of `nixosModules.nixrescue`. |
| `nixosModules.nixrescue` | `modules/nixrescue.nix`. |
| `nixosModules.rescueSystem` | `modules/rescue-system.nix` (the medium-agnostic rescue system). |
| `nixosModules.overlayStore` | `modules/overlay-store.nix`. |
| `nixosModules.selftest` | `modules/selftest.nix`. |
| `nixosModules.crashRecorder` | `modules/crash-recorder.nix` (for the main system). |
| `lib.mkRelease` | `lib/mkRelease.nix`. |
| `lib.mkReconciler` | `lib/mkReconciler.nix`. |
| `lib.mkSlotRescue` | `lib/mkSlotRescue.nix` (the generic slot wrapper). |
| `lib.mkUsbImage` | `lib/mkUsbImage.nix` (the raw USB image builder). |
| `lib.mkRescueKernel` | `lib/mkRescueKernel.nix` (the kernel/ZFS pairing guards). |
| `lib.mkRescueIso` | `lib/mkRescueIso.nix` (the hybrid live ISO builder). |
| `lib.mkRescueNetboot` | `lib/mkRescueNetboot.nix` (the netboot UKI builder). |
| `lib.mkVmGate` | `lib/vmGate.nix` (the machine QEMU/KVM boot gate). |
| `lib.firmware` | `lib/firmware.nix` (`subtrees`, `mkCuratedFirmware`). |
| `nixosConfigurations.rescue` | the generic example, x86_64-linux only. |
| `packages.x86_64-linux.curatedFirmware` | the curated firmware derivation. |
| `packages.x86_64-linux.vmGate` | the machine VM gate (x86_64 only; see `lib.mkVmGate`). |
| `checks.<system>.*` | the checks described below. |
| `formatter.<system>` | `nixpkgs-fmt`. |

## Usage

Use a placeholder repository URL for the input; the exact URL is wherever the
repository is published.

```nix
{
  inputs.nixrescue.url = "git+https://example.org/nixrescue.git";
}
```

On the rescue's own configuration (`host-a-rescue`, never on the main):

```nix
{ inputs, pkgs, ... }:
{
  imports = [
    inputs.nixrescue.nixosModules.nixrescue
    inputs.nixrescue.nixosModules.overlayStore
    inputs.nixrescue.nixosModules.selftest
  ];

  nixrescue = {
    enable = true;
    authorizedKeys = [ "ssh-ed25519 AAAA... operator" ];
    ssh.enable = true;
    gui.package = null;
    vault.device = null;
  };
}
```

On a consumer that builds and reconciles the release:

```nix
let
  rescueToplevel = nixosConfigurations.host-a-rescue.config.system.build.toplevel;

  release = inputs.nixrescue.lib.mkRelease {
    inherit pkgs;
    toplevel = rescueToplevel;
    name = "host-a";
    selfTest = true;
    mkUki = { kernelParamFile, ... }: inputs.nixboot.lib.mkUki {
      inherit pkgs;
      toplevel = rescueToplevel;
      name = "nixrescue";
      kernelParamFiles = [ kernelParamFile ];
    };
  };

  reconciler = inputs.nixrescue.lib.mkReconciler {
    inherit pkgs;
    name = "host-a";
    release = release.bundle;
    slots = [
      "/dev/disk/by-partlabel/nixrescue-a"
      "/dev/disk/by-partlabel/nixrescue-b"
      "/dev/disk/by-partlabel/nixrescue-c"
    ];
    signing = {
      enable = true;
      dbKey = "/run/secure-boot/db.key";
      dbCert = "/run/secure-boot/db.pem";
    };
    selfTest = { };
  };
in
{
  # The command to run: ${reconciler}/bin/nixrescue-reconcile-host-a
  # with the signed manifest's artifact path as its optional argument.
}
```

When the reconciler is built with `selfTest = { }`, the release passed to it
must have been built with `selfTest = true`; otherwise the bundle has no
`uki-selftest.efi` and reconciliation refuses it.

For a medium with exactly one rescue partition:

```nix
slots = [ "/dev/disk/by-partlabel/nixrescue" ];
updateMode = "in-place";
historyKeep = 1;
```

## Options

### `nixrescue.*` — `modules/nixrescue.nix`

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixrescue.enable` | boolean | `false` | Enable the rescue runtime contract on the rescue's own NixOS configuration. |
| `nixrescue.gui.package` | null or package | `null` | Package whose entrypoint raises a graphical session on demand; `null` means headless-only. |
| `nixrescue.authorizedKeys` | list of string | `[]` | Operator public keys installed for root; empty means console-only. |
| `nixrescue.ssh.enable` | boolean | `false` | Enable rescue sshd. Requires at least one entry in `authorizedKeys`. |
| `nixrescue.ssh.tpm2Credential` | boolean | `true` | Require the per-device TPM-sealed host key credential as sshd's only host key. One that was never sealed is refused. Needs systemd 259 or newer. |
| `nixrescue.ssh.credentialName` | string matching `[A-Za-z0-9_.-]+` | `"nixboot-initrd-hostkey"` | Credential name shared with systemd-stub on the ESP and the nixboot seal service. |
| `nixrescue.vault.device` | null or string | `null` | Block device to open as the vault; must be an absolute `/dev/` path; `null` means no vault. |
| `nixrescue.vault.unlockTimeoutSec` | positive integer | `120` | Seconds to wait for the vault passphrase before continuing as a local-only rescue. |
| `nixrescue.readyLine` | string | `"NIXRESCUE-READY"` | Machine-readable ready marker printed by `nixrescue-ready-marker`; required by the VM gate, which must be given the same value via `mkVmGate { readyLine = ...; }`. Must not be empty. |

When enabled, the module also sets the boot `PRETTY_NAME` to `nixrescue`,
installs `nixrescue-release-info`, adds `nixrescue-launch-gui` when
`gui.package` is set, adds `nixrescue-unlock-vault` when `vault.device` is
set, and installs a `nixrescue-ready-marker` service that prints the
authenticated release and resolved slot. The `nixrescue-release-info` command
reads `nixrescue.imageSha256`, `nixrescue.imageSize`, and `init` from
`/proc/cmdline` and fails if they are missing or malformed.

### `nixrescue.system.*` — `modules/rescue-system.nix`

The rescue system: vault unlock with a kernel-keyring passphrase cache, the sops bundle
handling, the operator account, the sshd Match block, NetworkManager, the mesh node hook,
the ZFS/cryptsetup tools and the debug capture. It is medium-agnostic -- the slot release,
the ISO and netboot all import it -- while slot machinery (`nixrescue.*` options, the
resolver, the TPM host-key gate) stays in `modules/nixrescue.nix`,
`modules/overlay-store.nix` and `modules/selftest.nix`.

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixrescue.system.operatorUser` | string | none (required) | The rescue operator's user name (wheel account); the bundle field is derived from it as `<operator>_password_hash`. |
| `nixrescue.system.adminSshKeys` | list of string | `[]` | Operator public SSH keys, installed for the operator (never root). |
| `nixrescue.system.bundle` | null or path | `null` | The sops-encrypted credential bundle; `null` composes no vault session. |
| `nixrescue.system.vaultDevice` | string | `"/dev/disk/by-partlabel/nixvault"` | Block device opened read-only as the vault. |
| `nixrescue.system.vaultMount` | string | `"/run/nixrescue/vault"` | Where the vault is mounted read-only. |
| `nixrescue.system.vaultTimeoutSec` | positive integer | `600` | Seconds the vault passphrase prompt waits. |
| `nixrescue.system.passphraseKeyTimeoutSec` | positive integer | `14400` | Seconds the typed passphrase stays in the kernel keyring (4 h). |
| `nixrescue.system.meshPackage` | null or package | `null` | Mesh daemon package; `null` disables the mesh unit entirely. |
| `nixrescue.system.meshNodes` | attrset of node | `{}` | Mesh node registry baked into the image, keyed by declared public key (public data only). |
| `nixrescue.system.extraMeshNodes` | attrset of node | `{}` | Additional nodes merged over `meshNodes`. |
| `nixrescue.system.meshRoutes` | list of string | `[]` | Regexes naming the tunnel routes the rescue keeps; empty keeps none (LAN-only). |
| `nixrescue.system.meshListeners` | list of string | `[]` | Regexes naming the declared mesh listeners the rescue binds; empty binds none. |
| `nixrescue.system.curatedFirmware` | null or package | `null` | Curated firmware wired to `hardware.firmware` when set. |
| `nixrescue.system.consoleKeyMap` | string | `"us"` | Console keymap; a consumer sets its operators' layout. |
| `nixrescue.system.supportedLocales` | list of string | `[ "en_US.UTF-8/UTF-8" ]` | Locales generated for this rescue. |

Bundle contract: the decrypted JSON carries `<operator>_password_hash` -- the field name is
derived from `nixrescue.system.operatorUser`, so a consumer renaming its operator renames
the bundle field to match -- and `wifi`, a list of `{ ssid, psk }` profiles installed in
bundle order (the first SSID gets the highest autoconnect priority). The vault also supplies
the sops age keys (`sopsAgeKeys/`), the mesh identity
(`overlayIdentity/yggdrasil-ng/identity.toml`) and optionally the machine's SSH host key.

The operator name, the keys, the bundle path, the vault device/mount, the mesh package and
node registry, the kept mesh routes/listeners, the curated firmware, the console keymap and
the locales are all consumer values (a consumer's `configs/rescue.nix`); this module ships
none of them. The units it renders are `nixrescue-unlock`, the `nixrescue-open-vault` and
`rescue-unlock-disks`/`rescue-forget` commands, `nixrescue-mesh` and `yggdrasil-ng` (when a
mesh package is set), and the `nixrescue.debug` capture units.

### `nixrescue.store.*` — `modules/overlay-store.nix`

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixrescue.store.slotDevices` | list of string | `[ "/dev/disk/by-partlabel/nixrescue" "/dev/disk/by-partlabel/nixrescue-a" "/dev/disk/by-partlabel/nixrescue-b" "/dev/disk/by-partlabel/nixrescue-c" ]` | Ordered raw squashfs devices the rescue UKI may use as its lower store; missing devices are skipped. |
| `nixrescue.store.espDevice` | null or string | `"/dev/disk/by-partlabel/ESP"` | ESP carrying the preference file; `null` disables the preference. |
| `nixrescue.store.pointerFile` | string | `"/EFI/nixrescue/current"` | Absolute path within `espDevice` of the preferred PARTLABEL. |
| `nixrescue.store.slotSearchSeconds` | positive integer | `120` | How long the initrd probes for a slot matching the UKI's digest, re-scanning every two seconds. |
| `nixrescue.store.deviceWaitSeconds` | unsigned integer | `30` | Maximum initrd wait for at least one declared slot device before probing. |

Importing this module is the opt-in; it has no `enable` option. It declares
`/` as tmpfs, the `/sysroot/nix/.ro-store`, `/sysroot/nix/.rw-store`, and
`/sysroot/nix/store` initrd mounts, the `nixrescue-resolve-slot` and
`nixrescue-prepare-overlay-dirs` initrd services, and the stage-2
`nixrescue-register-nix-paths` service.

### `nixrescue.selftest.*` — `modules/selftest.nix`

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixrescue.selftest.enable` | boolean | `true` | Compose the self-test capability; it runs only when the kernel command line carries `kernelOption`. |
| `nixrescue.selftest.kernelOption` | string | `"nixrescue.selftest"` | Kernel command-line option that selects the self-test. |
| `nixrescue.selftest.timeoutSec` | positive integer | `240` | Hard bound from boot; the initrd resets and the stage-2 timer writes a failed result and reboots. |
| `nixrescue.selftest.requireModules` | list of string | `[ "squashfs" "overlay" "loop" "vfat" ]` | Kernel modules that must exist as `/sys/module` entries. |
| `nixrescue.selftest.networkWaitSec` | positive integer | `30` | Seconds to wait for a global IPv4 address before the network check fails. |
| `nixrescue.selftest.sshdWaitSec` | positive integer | `30` | Seconds to wait for sshd before the check fails. |
| `nixrescue.selftest.resultsDir` | string | `"/EFI/nixrescue/selftest"` | Directory on the ESP receiving one JSON result per release, plus the latest boot log. |
| `nixrescue.selftest.evidenceLogBytes` | positive integer | `2097152` | Upper bound for the boot log written next to the JSON. |
| `nixrescue.selftest.releaseInfoCommand` | string | `"/run/current-system/sw/bin/nixrescue-release-info"` | Absolute command that reports the UKI-authenticated release identity. |
| `nixrescue.selftest.rebootCommand` | string | `"systemctl reboot -ff --no-block"` | Command used to leave the self-test boot. |
| `nixrescue.selftest.rebootBackstopSec` | positive integer | `30` | If the machine is still up this long after the reboot request, a detached process forces SysRq `b`. |
| `nixrescue.selftest.wifi.enable` | boolean | `false` | Bring WiFi up in the self-test from a credential sealed to the self-test UKI's TPM PCR 11. |
| `nixrescue.selftest.wifi.ssid` | string | none (required when `wifi.enable = true`) | The one WiFi network the self-test joins. Set it in the consumer's values (`configs/rescue.nix`), never in this repo; enabling WiFi without it fails at evaluation time rather than joining a built-in name. |
| `nixrescue.selftest.wifi.credentialName` | string matching `[A-Za-z0-9_.-]+` | `"nixrescue-wifi"` | Base name of the sealed credential and NetworkManager profile. |
| `nixrescue.selftest.wifi.credentialDir` | string | `"/EFI/nixrescue/wifi"` | Directory on the ESP carrying the sealed credential and its PCR policy. |
| `nixrescue.selftest.wifi.interfaceWaitSec` | positive integer | `30` | Seconds to wait for a usable NetworkManager WiFi device. |
| `nixrescue.selftest.wifi.connectTimeoutSec` | positive integer | `30` | Total budget for NetworkManager to activate the WiFi profile. |

Importing the module is the opt-in; the self-test is otherwise dormant. It
checks command resolution, slot resolution and the authenticated RAM copy,
the required kernel modules, visible block devices, optionally WiFi, a global
IPv4 address, sshd, and ESP writability. It writes a JSON result and a boot
log to the ESP and reboots. A stage-1 watchdog and a stage-2 timer enforce
`timeoutSec`; the self-test UKI also carries `panic=10` and
`systemd.watchdog_sec=60`.

## Crash recorder

`nixosModules.crashRecorder` is for the **main** system, not for the rescue. It
keeps the kernel's last messages when that system panics, for a fault that
leaves nothing in the logs or in the firmware's store.

A part of the memory is reserved at boot (`crashkernel=`), and a reserve kernel,
the same image as the booted one, is loaded there with a small initrd. A panic
starts it. It reads the messages of the crashed kernel from `/proc/vmcore`,
prints them to the serial port (the last 64 KiB first), writes them to
`crash/<date>.txt` on a vfat filesystem, usually the boot partition, and
restarts the machine.

**It saves kernel messages and nothing else.** The memory image holds disk keys
and the filesystem is not encrypted: no dump of the memory is written, the
reserve system has no network, no shell and no way to unlock anything, and the
reader (a patched `vmcore-dmesg`) prints nothing from a damaged message buffer
that it cannot show to be a message.

The reader is [kexec-tools](https://git.kernel.org/pub/scm/utils/kernel/kexec/kexec-tools.git)
with `modules/crash-recorder-vmcore-dmesg.patch`. The file that patch changes,
`util_lib/elf_info.c`, is `SPDX-License-Identifier: GPL-2.0-only`.

```nix
{ inputs, ... }:
{
  imports = [ inputs.nixrescue.nixosModules.crashRecorder ];
  nixrescue.crashRecorder = {
    enable = true;
    reservedMemory = "512M";
    serialPort = "ttyS0";
    serialSpeed = 115200;
    # bootDevice = the device of fileSystems."/boot"
    keep = 5;
  };
}
```

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixrescue.crashRecorder.enable` | boolean | `false` | Switch the recorder on. Off, the system is the same as without the module. |
| `nixrescue.crashRecorder.reservedMemory` | string | none (required) | Memory reserved for the reserve kernel. |
| `nixrescue.crashRecorder.serialPort` | string | none (required) | Serial port the messages are printed to. |
| `nixrescue.crashRecorder.serialSpeed` | positive integer | none (required) | Its speed in baud. |
| `nixrescue.crashRecorder.bootDevice` | string | `config.fileSystems."/boot".device` | Block device of the vfat filesystem the messages are written to. |
| `nixrescue.crashRecorder.keep` | positive integer | none (required) | Number of texts kept there. |

The reservation takes effect at the next boot. The unit `crash-recorder` then
loads the reserve kernel and reads the UUID of that filesystem. It fails if
the loading fails, or if no UUID can be read; in the second case the reserve
kernel stays loaded and prints to the serial port only. The disk has to be reachable through SATA or USB
drivers. While the reserve kernel is loaded, a panic starts it before the
pstore back ends run, so pstore keeps nothing of that panic. Which events end
in a panic (`panic_on_oops`, `hardlockup_panic`) stays the system's own
setting.

## Library functions

### `lib.mkRelease`

```nix
mkRelease {
  pkgs
  toplevel
  mkUki
  name ? "nixrescue"
  compressionLevel ? 22
  selfTest ? false
}
```

Builds one squashfs from `toplevel`, records its SHA-256 and byte length,
calls the supplied `mkUki` to embed those values in a UKI, and returns:

| Attribute | Content |
| --- | --- |
| `bundle` | directory with `image`, `uki.efi`, `image-sha256`, `image-size`, `init-path`, `toplevel-path`, and, with `selfTest`, `uki-selftest.efi`. |
| `image`, `imageMetadata`, `initPath`, `toplevel`, `uki` | the individual build products. |
| `ukiSelfTest` | the self-test UKI when `selfTest` is true, otherwise `null`. |

The function verifies that the UKI carries the image digest and size in its
`.cmdline` section; with `selfTest = true`, the self-test UKI is checked as
well and must also carry `nixrescue.selftest`.
There is no build-timestamp option: release identity is the image digest and
size embedded in the signed UKI.

### `lib.mkReconciler`

```nix
mkReconciler {
  pkgs
  name
  release
  slots
  updateMode ? "atomic-slots"   # or "in-place"
  espMountPoint ? "/boot"
  espFileName ? "nixrescue.efi"
  pointerFile ? "/EFI/nixrescue/current"
  historyKeep ? 3
  signing ? { enable = false; dbKey = null; dbCert = null; }
  selfTest ? null
  stateDir ? null               # default /var/lib/nixrescue/<name>
}
```

`atomic-slots` requires at least three slots and `historyKeep >= 2`;
`in-place` requires exactly one slot and `historyKeep == 1`. The ESP at
`espMountPoint` must be a mounted vfat filesystem. Signing with `sbsign` and
verification with `sbverify` happen only when `signing.enable` is true;
otherwise the UKIs are copied and only their `MZ` header is checked. The key
and certificate are read at reconciliation time; production private keys
should not be placed in the Nix store.

The generated command is `nixrescue-reconcile-<name>`. It accepts the signed
manifest's artifact path as its optional first argument and refuses any path
other than the release compiled into the closure. In `atomic-slots` mode it
writes an inactive slot, verifies the written bytes, and installs the current
UKI and ESP pointer last; older UKIs are rotated as
`nixrescue-prev.efi`, `nixrescue-prev-2.efi`, and so on. In `in-place` mode
it rewrites the single slot, verifies the read-back digest, then installs the
matching UKI and pointer; there is no on-medium rollback. A repeat pass with
an unchanged release uses a cheap coherence check of the ESP file, pointer,
and first 4 MiB of the slot; `NIXRESCUE_FULL_VERIFY=1` forces the full check.

With `selfTest` set, `passthru.selfTest` exposes the generated tools:

| Attribute | Command | Purpose |
| --- | --- | --- |
| `record` | `nixrescue-selftest-record-<name>` | Read self-test JSON results from the ESP into per-slot state. |
| `arm` | `nixrescue-selftest-arm-<name>` | Arm the next boot as a one-shot self-test entry when no pass exists. |
| `maintain` | `nixrescue-maintain-<name>` | Run `record`, `reconcile`, the VM test when configured, `arm`, and the WiFi seal when configured. |
| `boot` | `nixrescue-selftest-boot-<name>` | Post-boot `record`, `arm`, and WiFi seal refresh. |
| `vm` | `nixrescue-selftest-vm-<name>` | Run the configured QEMU boot test for a pending slot write. |
| `wifi` | `nixrescue-wifi-seal-<name>` | Refresh the sealed WiFi credential; `null` unless WiFi is configured. |

`selfTest` sub-arguments: `entryId` (default `"nixrescue-selftest.efi"`),
`resultsDir` (default `"/EFI/nixrescue/selftest"`), `timeoutSec` (default
`180`), `vmTest` (default `null`, with `command`, `path ? []`, `timeoutSec ?
900`), and `wifi` (default `null`, requiring `sopsFile`, `pcrKeyFile`,
`pcrPublicKey`, and `ssid`, with optional `sopsAgeKeyFile`, `credentialName`, and
`credentialDir`).

A failed VM boot test is recorded and not retried automatically; the working
rescue is left unchanged until the release changes or the failure marker is
removed. In `atomic-slots` mode with a VM test configured, publication waits
for that test to pass.

### `lib.mkSlotRescue`

```nix
mkSlotRescue {
  adminSshKeys
  bundle
  meshPackage
  curatedFirmware
  operatorUser
  extraMeshNodes ? {}
  extraAdminKeys ? []        # test-only
  wifiSsid ? null
  wifiEnable ? true
  sshEnable ? true
  sshTpm2Credential ? false
  stickLabel ? "NIXRESCUE"
  meshNodes ? {}
  meshRoutes ? []
  meshListeners ? []
  vaultDevice ? null
  vaultMount ? null
  vaultTimeoutSec ? null
  passphraseKeyTimeoutSec ? null
  consoleKeyMap ? null
  supportedLocales ? null
}
```

The generic slot wrapper: it composes `nixosModules.rescueSystem` and the
self-test module with the slot-only overrides a rescue booted from an
authenticated squashfs slot needs, and returns a module matching the
rescue system's argument shape. Compose it alongside
`nixosModules.nixrescue` and `nixosModules.overlayStore`, as the generic
example does with neutral values (empty keys, `bundle = null`, no mesh,
WiFi self-test off, sshd off) so it stays evaluable; fleet consumers pass
their own values.

| Behaviour | Detail |
| --- | --- |
| Keys and sshd | `nixrescue.authorizedKeys`, `nixrescue.ssh.enable` and `nixrescue.ssh.tpm2Credential` are forced from the arguments (`adminSshKeys ++ extraAdminKeys`); the same keys also land on the operator account. Enabling ssh without a key is rejected at wrapper-call time. |
| Headless | `nixrescue.gui.package` is forced to `null` -- a slot image is a text console. |
| Self-test WiFi | `nixrescue.selftest.wifi` is enabled from `wifiSsid`; the SSID is required whenever it is enabled (no default anywhere). |
| Stick ESP profiles | `nixrescue-esp-profiles` imports NetworkManager profiles from `<ESP>/rescue/nm/*.nmconnection` on the partition labelled `stickLabel` (default `NIXRESCUE`, set by `lib.mkUsbImage`) into `/run/NetworkManager/system-connections`; never an internal ESP. |
| Self-test guard | `nixrescue-unlock` carries `ConditionKernelCommandLine = "!nixrescue.selftest"`, so a self-test boot never prompts for a passphrase (only when a bundle is composed). |
| Ordering | `nixrescue-tb-authorize` (Thunderbolt/USB4 authorisation) is ordered `before = [ "nixrescue-resolve-slot.service" ]`, so a stick behind a dock appears before the resolver looks. |
| Diagnosis | `nixrescue-diag` is wired as `OnFailure` of the slot resolver and writes the diagnosis to every writable FAT partition with the stick label (under `rescue/diag/`) and to the console. It reports devices and labels only, never hostnames or addresses. |

`bundle = null` is accepted and disables the bundle install (no vault
session), exactly as in `nixosModules.rescueSystem`; `meshPackage = null`
disables the mesh. Signing and ESP-pointer publication stay with the
reconciler/consumer.

### `lib.mkUsbImage`

```nix
mkUsbImage {
  pkgs
  release
  slotLabel ? "nixrescue-a"
  slotMiB ? 1024
  espMiB ? 128
}
```

Builds a bootable raw USB image of a release: a GPT disk with a FAT ESP
holding systemd-boot as the removable-media default
(`EFI/BOOT/BOOTX64.EFI`, ESP type GUID `C12A7328-...`) and the release UKI
as `EFI/Linux/nixrescue.efi`, plus one slot partition (`slotLabel`) holding
the release's raw squashfs image. The ESP is labelled `NIXRESCUE` -- the
generic stick label the slot wrapper and the debug capture look for.
`release` is a release bundle directory (the `bundle` output of
`lib.mkRelease`) or the whole `mkRelease` attrset, whose `bundle` is then
used.

The firmware starts systemd-boot, never the UKI directly (firmware load
options would otherwise replace the UKI's authenticated command line where
Secure Boot is off). `loader.conf` sets `timeout 3`, `default
nixrescue.efi`, `editor yes` (an editable command line is one more way in
where Secure Boot is off) and `console-mode keep`. A debug entry
(`loader/entries/nixrescue-debug.conf`) repeats the UKI's own `.cmdline`
section -- so `init=` and the image digest stay exactly the authenticated
ones -- plus `nixrescue.debug` and verbose logging.

Size gate: if the release image exceeds `slotMiB`, the build fails instead
of laying out a partition that cannot hold it. The image is `sfdisk
--verify`ed before it is produced. The UKI is copied unsigned: boot it
where Secure Boot is off, or sign it first. Signing and ESP-pointer
publication stay with the reconciler/consumer.

### `lib.mkRescueKernel`

```nix
mkRescueKernel {
  rescueKernelPackages
  rescueZfsPackage
  minKernelVersion
}
```

A module setting `boot.kernelPackages` and `boot.zfs.package` from the
consumer's arguments, with four eval assertions: the kernel is at least
`minKernelVersion`; the ZFS userland version matches the kernel-module
package the kernel set selects for it (`kernelModuleAttribute`, and a set
providing no such package fails with the attribute named); nothing
downstream substitutes another ZFS package; and nothing substitutes
another kernel set. `minKernelVersion` has no default -- the supported
kernel floor is a consumer policy. The kernel line itself (which distro
kernel set, which ZFS package built for it) is likewise a consumer value,
supplied by the consumer's own values file (for example a `configs/rescue.nix`
in the consuming flake), never baked into this repo. Assertion messages
name the versions involved and no host or fleet facts.

### `lib.mkRescueIso`

```nix
mkRescueIso {
  nixpkgs
  system
  nixfs
  nixfsLib
  rescueSystemModule
  rescueKernel
  volumeID ? "RESCUE"
  baseName ? "rescue"
}
```

Returns a `nixosSystem` result for a hybrid live ISO of the rescue system:
nixpkgs' `iso-image.nix` over `installation-cd-minimal`, the rescue-system
module, nixfs's repair toolchain, and the kernel module (typically
`lib.mkRescueKernel { ... }`). The image is EFI- and USB-bootable
(`makeEfiBootable`/`makeUsbBootable`), its store is squashed with
`zstd -Xcompression-level 19`, `copytoram` is in the kernel params (the
default boot entry copies the store to RAM), and `boot.loader.timeout`
is forced to 5. The ISO derivation is `config.system.build.isoImage` of
the result. `volumeID` (the label stage 1 mounts by) and `baseName` are
neutral arguments with the defaults shown. No custom ISO tool: the
builder adopts nixpkgs' live-media path wholesale.

### `lib.mkRescueNetboot`

```nix
mkRescueNetboot {
  nixpkgs
  system
  nixfs
  nixfsLib
  rescueSystemModule
  rescueKernel
  mkUki
  netbootClosureModule
}
```

Returns a `nixosSystem` result for a netboot UKI of the rescue system:
nixpkgs' netboot module builds the squashfs store inside its netboot
ramdisk (`config.system.build.netbootRamdisk`, zstd-19 ceiling kept),
and the UKI carrying it -- `config.system.build.netbootUki` -- is built
by the consumer's `mkUki` with `"${netbootRamdisk}/initrd"` as its
initrd and a neutral `osReleaseText` (`ID=nixrescue`). How the store is
discovered at boot is not re-implemented here: the stage-1
closure-discovery unit comes from the `netbootClosureModule` argument
(nixboot's generic netboot closure module, being cut in
`corbet-nix/nixboot-corbet-ch`), and generic UKI assembly there likewise
owns the custom-initrd `mkUki` shape. Both arguments are required with
no default that reaches a private host: `null` fails at builder-call
time naming the nixboot deployer to source them from. nixboot is not a
hard input of this repo -- a consumer passes `inputs.nixboot.lib.mkUki`
and nixboot's closure module in, exactly as it passes `mkUki` to
`lib.mkRelease`. If nixboot's netboot slice has not landed yet, wire
against its documented shape (`mkUki { pkgs, name, toplevel, initrd,
osReleaseText, kernelParamFiles ? }` plus a closure module defining the
discovery unit); this composition needs no change when it lands.
nixpkgs' `netbootIpxeScript` and `kexecTree` outputs are kept.

### `lib.mkVmGate`

```nix
mkVmGate {
  pkgs
  readyLine ? "NIXRESCUE-READY"
  expectedKernel ? null
  vaultLabel ? "nixvault"
}
```

Builds `nixrescue-vm-gate`, the machine QEMU/KVM boot gate (B) for a
written rescue slot or slot image. It builds a throwaway GPT disk in the
caller's work directory -- a FAT ESP carrying the destined UKI at the
removable-media fallback path (`EFI/BOOT/BOOTX64.EFI`), one slot
partition labelled with the slot's PARTLABEL holding a byte copy of the
slot, and, when a vault image is supplied, one vault partition -- boots
that disk under OVMF (KVM when available), and passes only when the
rescue's ready line for the exact release digest (and slot label)
appears on the serial log before the timeout.

`readyLine` is the consumer module's own ready marker: the generic
default suits the example, and a consumer whose rescue module prints a
different marker passes that marker here -- no fleet string is baked
in. A consumer sets one value in its values file and passes it both to
`nixrescue.readyLine` and to `mkVmGate { readyLine = ...; }`.
`expectedKernel`, when set, makes image mode (`--slot-image`)
additionally require the guest kernel banner to name exactly that
kernel release (the text `uname -r` reports); when `null` the kernel
check is skipped. Vault images are produced by the consumer's own
tooling and passed in with `--vault`; this builder never makes one.

Wire it as the reconciler's B command (`selfTest.vmTest.command`):

```nix
selfTest.vmTest.command = "${vmGate}/bin/nixrescue-vm-gate";
```

`lib.mkReconciler`'s VM tool invokes that command with `--release
<digest> --size <bytes> --device <slot> --label <partlabel> --uki
<staged UKI> --work <dir> --timeout <sec>` (plus `--vault <file>` on an
atomic medium).

| Argument | Required | Purpose |
| --- | --- | --- |
| `--release <sha256>` | yes | Release image SHA-256 (64 hexadecimal characters). |
| `--size <bytes>` | yes | Release image size in bytes (positive integer). |
| `--label <partlabel>` | yes | Slot PARTLABEL the guest must resolve. |
| `--uki <file>` | yes | Destined UKI, booted from the ESP fallback path. |
| `--work <dir>` | yes | Scratch directory for the temporary disk and serial log. |
| `--device <block device>` | one of the two | Slot mode: bytes are copied out of the device (`--size` of them). |
| `--slot-image <file>` | one of the two | Image mode: a raw slot image file whose byte size must equal `--size`. |
| `--vault <file>` | no | Consumer-made vault image, attached as the `vaultLabel` partition. |
| `--remote <host>` | no | Run the gate on this host over ssh; the consumer supplies the host (no host or address is baked in). The gate closure is copied there with `nix copy`, the UKI/slot image/vault with scp, and the gate runs itself there with `--local`. |
| `--local` | no | Force local execution (used by the remote leg itself). |
| `--timeout <seconds>` | no | Boot timeout (default 900). |

Exit codes: `0` the ready line for this release was seen (image mode:
and the expected kernel, when configured); `1` boot finished or timed
out without it, a kernel mismatch, or an operational failure (disk
build, QEMU, the remote leg); `2` usage/argument validation, `--help`
included.

`packages.x86_64-linux.vmGate` is the example build of the gate for the
rescue system (x86_64 only, matching the example's architecture limit:
lib/vmGate.nix bakes in the x86_64 OVMF firmware paths). A consumer on
another architecture calls `lib.mkVmGate` with its own `pkgs`.

## Example and firmware

`examples/rescue` is a generic `nixosConfigurations.rescue` (x86_64-linux),
not a host configuration. It composes the nixrescue module, the slot
wrapper (`lib.mkSlotRescue`, which imports the rescue system and the
self-test module), the overlay-store module, nixfs's repair toolchain, and
curated firmware.
It sets no host identity, leaves `authorizedKeys` empty, keeps sshd off, and
points `gui.package` at nixscroll's `scroll` package with `foot` as the
terminal (the slot wrapper forces `gui.package` to `null`, so the example's
GUI is installed but unlaunched -- a headless slot consumer relies on
exactly that forcing). `hardware.enableRedistributableFirmware` is `false`
and `hardware.firmware` receives only the curated derivation.

`lib.firmware` exposes `subtrees`, the reviewable list of whole vendor
subtrees (`amdgpu`, `i915`, `xe`, `intel`, `mediatek`, `amd-ucode`), and
`mkCuratedFirmware { pkgs, source ? pkgs.linux-firmware, subtrees ?
subtrees }`. The function copies each selected subtree whole and resolves the
flat-name, partial-directory, and cross-vendor symlink traps documented in the
file header.

## Checks

`checks` is generated for `x86_64-linux` and `aarch64-linux`; `crash-recorder`,
`crash-recorder-reader`, `release-contract` and `rescue-image-fits-slot` exist
only on `x86_64-linux`.

| Check | What it verifies |
| --- | --- |
| `eval-tests` | Evaluation-only tests of `modules/nixrescue.nix`: defaults, assertions, generated packages, sshd gating, GUI pointer, vault helper, and the removed `builtAt` option. |
| `ssh-credential` | The command that guards the rescue's sshd, with the real `systemd-creds` and a software TPM: a sealed host key passes, one that was never sealed and a missing one do not. |
| `rescue-system` | Eval/build tests of `modules/rescue-system.nix` on a minimal consumer configuration: unlock units, the keyring passphrase cache, operator keys, the sshd Match block, mesh on/off, and the required-operator failure. |
| `crash-recorder` | x86_64-linux. Eval tests of `modules/crash-recorder.nix`: switched off it leaves the system unchanged, switched on it reserves the memory, adds the unit and initrd and demands the machine's facts. |
| `crash-recorder-reader` | x86_64-linux. Runs the patched `vmcore-dmesg` on a synthetic, then damaged, message buffer: it prints messages of the buffer and nothing else. |
| `slot` | Eval/build tests of `lib/mkSlotRescue.nix` (the generic slot wrapper): forced keys/sshd, the headless GUI, the self-test WiFi SSID and passphrase guard, the ESP-profile import, Thunderbolt ordering, the boot diagnosis, `bundle = null`, and the required-SSID failure. |
| `rescue-media` | Eval tests of `lib/mkRescueKernel.nix`, `lib/mkRescueIso.nix` and `lib/mkRescueNetboot.nix` over fake kernel/ZFS fixtures: kernel-minimum and ZFS-matching failures, the rendered ISO (EFI/USB bootable, volumeID, zstd-19, `copytoram`, forced timeout), and the netboot config (injected closure unit, UKI built via the injected `mkUki` stub with the netboot ramdisk). |
| `usb-image` | Builds a USB image from a fake release with `lib/mkUsbImage.nix`: GPT partitions and GUIDs, ESP contents (`BOOTX64.EFI`, the UKI entry, loader entries including the debug entry with the release `init=` and digest), the slot bytes, and the `slotMiB = 1` size-gate refusal. |
| `vm-gate` | Builds `lib/vmGate.nix` (`nixrescue-vm-gate`, shellchecked by the build) and proves argument validation exits 2 with usage (`--help`/no-args, bad digest, missing `--device`/`--slot-image`), `--remote` as a pure argument, and no remote hostname/address or fleet literal in the built script. Does not boot QEMU. |
| `rescue-vm-test` | A direct-boot QEMU VM reaches `multi-user.target`, sshd accepts the operator key, the nixfs toolchain runs, the GUI launcher runs, `nixrescue-release-info` fails without a UKI, and a synthetic LUKS + btrfs disk is found, unlocked, mounted, and read back. |
| `rescue-uefi-boot-vm-test` | OVMF loads a real UKI from a real ESP. The initrd honours a pointer, falls back on a bad pointer, authenticates the signed byte range, uses the RAM copy, mounts a writable overlay, and loads the Nix database. It rejects a valid squashfs carrying the wrong signed digest. |
| `slot-choice` | The table-driven slot-choice policy in `lib/slot-choice.sh`, the same code embedded in the reconciler. |
| `selftest-tools` | Every generated self-test tool (`record`, `arm`, `maintain`, `boot`, `vm`, `wifi`) builds and passes shellcheck. |
| `selftest-arm-test` | Real EFI variables: arming sets the one-shot; a consumed one-shot with no new result becomes a synthetic failure; a new result, a pending one-shot, or an older armed record is not judged; a pass removes the entry. |
| `selftest-vm-claim` | The VM gate consumes `pending-b` before running on every path; interrupted runs restore the trigger. |
| `selftest-vm-test` | Three real UEFI boots: a fully passing self-test over WiFi, a PCR policy mismatch recorded as failure, and a stage-2 deadline recording failure and resetting the machine. |
| `selftest-wifi-seal` | TPM seal/unseal on swtpm: the signed PCR 11 policy unseals; a signature for another image does not. |
| `reconciler-script` | Builds the reconciler with a fake release, catching quoting and Bash-generation failures. |
| `reconciler-vm-test` | Real GPT A/B/C and one-slot media: manifest rejection, signature verification, read-back hashing, publication order, history rotation, no-mutation rejects, in-place rewrite, B-result bookkeeping, and idempotence. |
| `release-contract` | Builds the example release bundle, proving the UKI embeds the image digest and size. |
| `rescue-image-fits-slot` | Fails the build if the example image exceeds the illustrative 1024 MiB slot passed by `flake.nix`. |

Run the checks with `nix flake check` (checks the current system's outputs) or
`nix build .#checks.<system>.<check>` for one check.

`rescue-vm-test`, `rescue-uefi-boot-vm-test`, `selftest-vm-test`, `selftest-arm-test`,
`selftest-wifi-seal` and `reconciler-vm-test` start virtual machines and are not in
`checks`: they are in `lib.checkSets.on-demand.<system>`, which neither `nix flake check`
nor a CI job builds, so what only they prove is not checked by a push. By hand:
`nix build .#lib.checkSets.on-demand.x86_64-linux.rescue-vm-test`.

CI is driven by a shared `ccid` runner. `.ci/ccid.toml` declares `native`,
`eval`, `list`, and `all-systems`; the `verify` job in `.ci/jobs.json` selects
`native` and `list`, and runs `bash .ci/run-cached.sh`. That script accepts
`CHECKS` set to `native,eval,list` or `native,list`, runs the `native` and
`list` checks from cache, and runs `eval` (which evaluates every system
without building) when selected. `all-systems` is declared but not selected
because the heavy runner is x86_64 only. `.forgejo/workflows/ci.yml` is the
Forgejo adapter for the same job.

## Explicit boundaries

- There is no `nixrescue.kernel.*` option; the kernel is fixed by which
  `toplevel` is passed to `lib.mkRelease`.
- There is no `nixrescue.builtAt` option.
- There is no `apps.*` output and no `desktop.enable` option; a consumer adds
  tools through ordinary `environment.systemPackages`.
- The vault option names a device and a timeout only; container contents and
  packing are not part of this repository.
- No firmware boot-entry registration or Secure Boot key enrollment is
  performed. The only EFI variable written is the systemd-boot one-shot set by
  the self-test arm tool via `bootctl set-oneshot`.
- Transport, activation, and release ordering are not implemented here.
