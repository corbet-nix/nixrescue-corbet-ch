# Design notes

The reasoning behind the release mechanisms this repo actually ships. Host-specific
facts (which machine, which measurement was taken where) live outside
this repo on purpose — everything below is the mechanism, portable to any
consumer.

## Target composition boundary

The common host model separates device class from boot role. `nixarch`,
`nixnas`, and `nixvps` are device-class adapters; `primary` and `nixrescue`
are boot roles. A container is an explicit no-boot case with no ESP or
firmware actuator. The same intent should be visible across NixOS,
system-manager, and Home Manager where the plane can participate, without
inventing a Home Manager boot actuator.

Within that model, nixrescue owns only recovery content and runtime. nixboot
produces and verifies the UKI/ESP artifact around it. nixdeploy is the
delivery specialist: scheduling, authenticated transport, post-health reconciliation,
activation, rollback, reimage, and typed outcomes. The private
composition selects the class and role and supplies every real host, disk,
identity, endpoint, key, and production-policy fact.

`lib.mkRelease` makes the signed-manifest unit; `lib.mkReconciler` owns the
content-specific raw-slot and UKI pairing. nixdeploy passes the exact authenticated artifact to
that command. A/B/C media provide interruption-safe rotation; an explicitly declared single-slot
medium provides verified in-place repair without pretending it has rollback. The obsolete
whole-device maintainer path is removed.

## Storage format: squashfs, not erofs, not f2fs

The rescue image is one read-only artifact, read into RAM once and then
served from page cache — never rewritten in place. Under that shape,
`mksquashfs -comp zstd -Xcompression-level 22 -b 1M` beat both alternatives
tried:

- **erofs at the same compression level came out larger, not smaller, and
  took roughly twenty times longer to build.** Its real advantage —
  fixed-output-size pclusters giving better random-read latency — is moot
  for an image that lives in RAM after first touch. Separately,
  `-Ededupe` silently disables multi-threading for the *entire* erofs-utils
  run (a one-shot global flag, not per-file), independent of `--workers` —
  worth knowing if erofs is ever revisited for a different shape of image.
- **f2fs does not release blocks unless a write path explicitly asks.**
  Compression reserves the *uncompressed* block count against the inode
  until `release_cblocks` runs, so every write path has to remember to
  release, and it is easy for one not to. f2fs earns its keep on a
  genuinely mutable store living on flash; it is the wrong tool for a
  write-once image.

`-b 1M`, squashfs's maximum block size, trades "reading one byte
decompresses a whole megabyte" for the best ratio at that level — a real
cost when loop-mounting for random access, irrelevant once the image is
RAM-resident with pages cached after first touch.

## Medium layout in the current implementation

Raw partitions, one squashfs `dd`'d onto each — no containing filesystem.
Nothing to fsck, nothing to corrupt in the ordinary sense: a slot is a valid
squashfs superblock or it is not, and `mount -t squashfs` reads it straight
off the block device. Equal slot size across every target medium is what
lets one image be one artifact with one size budget; per-device identity
belongs in the vault, not in the rescue image itself.

At boot the resolver authenticates a slot's raw bytes against the digest and
byte length embedded in the UKI, then copies exactly those bytes into a tmpfs
file under the initrd's `/run`, re-hashes the copy, and loop-mounts the copy
as the lower store (`modules/overlay-store.nix`). The mounted object is
therefore the object whose digest was verified, and the boot medium is never
read again — the stick can be pulled. Only when MemAvailable cannot cover 2x
the image does the slot itself stay the lower store, and the resolver logs
which of the two it used.

The slot count is a device-class fact. On a three-slot medium, current and previous remain
protected while a new release lands in the third. On an explicit one-slot medium, the reconciler
first completes and verifies the replacement UKI, then rewrites and reads back the sole squashfs,
and publishes the matching UKI last. It records no fictional previous generation: power loss
during that raw write requires repair from the next successful main boot.

Slots are found by partition name, which makes the naming rule part of this
contract rather than a habit of whichever tool carved the medium. A
partition takes the bare name of the module that owns its content
(`nixrescue`, `nixvault`), and an `-a`/`-b`/`-c` suffix only on a medium
carrying several of that same role. There is deliberately no `-slot`/`-part`
infix: the GPT type code already says *what* a partition is, so the name
only has to say *whose* it is. `examples/rescue`'s probe globs `nixrescue*`
to match both shapes. A medium named any other way fails silently rather
than loudly — a glob matching nothing expands to itself, every existence
test on it then fails, and the image boots to no store at all.

The UKI embeds the squashfs SHA-256 digest and byte length as well as the exact
`init=/nix/store/.../init`. The initrd hashes a candidate's signed byte range before mounting it,
then checks the pathname and `nix-path-registration`. A store pathname is not an integrity proof:
an attacker can manufacture it inside another squashfs. The ESP pointer is only a performance hint
among digest-compatible slots.

## Release identity is content; freshness is delivery state

The rescue closure contains no build timestamp. In a pure build, a wall-clock timestamp would be
fabricated; using a consumer flake's last-modified time instead would turn every unrelated consumer
commit into a new rescue image. Neither value says when the immutable bytes were actually
published or last reconciled.

The signed UKI already authenticates the useful runtime identity: squashfs SHA-256, byte length,
and exact init path. `nixrescue-release-info` reads those fields from `/proc/cmdline` and fails
closed when they are absent or malformed. Publication age, selected target revision, and the last
coherent reconciliation outcome remain manifest and nixdeploy concerns. This keeps identical
content at an identical store path while still making delivery staleness observable at the layer
that can know it truthfully.

## Boot flow

```
boot → firmware verifies the host-signed UKI
     → signed image digest authenticates a raw slot before the initrd mounts it
     → embedded init path confirms the release is internally coherent
     → rescue OS up from a plaintext slot        (zero crypto in the content path)
     → operator PUBLIC keys come from the shared image
     → device TPM unseals only its SSH host identity
        (missing credential or PCR mismatch: sshd stays down, console stays usable)
     → a vault's passphrase, if one is configured, at the console or over SSH
        (systemd-ask-password, the same pattern a boot-arbitration module's
         own initrd remote-unlock already uses elsewhere in this family)
     → vault opens → real identity → normal reachability
     → passphrase times out → still a fully usable, local-only rescue
```

Public keys live in the image because they are not secret. The TPM credential gates only SSH
identity and never decrypts a vault or disk. Every useful data container still requires the
operator's passphrase. Its runtime producer is shared across planes through
`nixboot.lib.mkTpmSshCredential`; no rescue derivation generates or contains a device identity.

## Self-test WiFi credential

The unattended self-test (C) runs without a vault passphrase, so it cannot import the WiFi profiles
the vault carries. On a machine without a wired NIC, the reconciler seals one home SSID's PSK from
the same sops bundle against the installed self-test UKI's TPM PCR 11 with a signed PCR policy, and
writes only the ciphertext, the policy public key and the signed policy to the ESP. The self-test
decrypts it into tmpfs, hands it to NetworkManager through a 0600 profile in `/run`, checks the
network, then deletes the profile and shreds the plaintext. sops remains the only source of truth;
the sealed credential is a derived delivery copy.

A rescue update changes PCR 11, so the reconciler regenerates the signed policy and re-seals; until
it does, the self-test reports `WiFi credential stale — re-seal pending [stale]` instead of a
generic network failure. A persisted TPM canary makes the reconciler notice a cleared TPM, and the
seal is idempotent when nothing changed. A signed policy (not a fixed PCR set) is used so a routine
rescue update only needs the new UKI's measurement signed, not the PSK re-sealed by hand.

The signed value is PCR 11 after the boot phases `enter-initrd:leave-initrd:sysinit:ready`: the
UKI's sections as systemd-stub measures them, then one extension per systemd-pcrphase barrier.
NixOS runs no phase barrier unless asked, so `nixrescue.selftest.wifi.enable` turns them on in
stage 1 and stage 2 (with `FailureAction=none`: a rescue must boot even when a TPM extension
fails, and a missed extension only keeps the credential sealed). The first hardware self-test
(Elitebook, release 9621616c, 2026-11-10) lacked them: PCR 11 stayed at the stub's value,
systemd-creds found no signature for it (`ENOSTR`, "Device not a stream"; systemd 261.0 reports the
same failure as `ENXIO`), and the self-test called that "stale". Each failure now carries its
class, read from systemd-creds' own debug messages rather than the errno text, and the boot's
PCR 11:
`absent`, `stale`, `tpm-changed`, `credential-corrupt` and `signature-mismatch` are fixed by the
next re-seal; `pcr-policy-mismatch` (the seal is for this UKI but the boot measured something
else), `pcr-state-mismatch`, `tpm-lockout`, `no-tpm` and `decrypt-error` are not. The self-test VM
boots the built UKI through TCG-enabled OVMF on swtpm, asserts that the measured PCR 11 equals the
predicted `ready` value and that the credential unseals, then boots once more against a seal
whose prediction stops a phase short and asserts the `pcr-policy-mismatch` class.

### The radio and the connection

The second hardware self-test (Elitebook, release 45c46252, 2026-11-10) unsealed the credential
and still reported `no WiFi interface is present`. The self-test looked the interface up once, at
its start, with `nmcli ... | awk ...`, and `awk` was on neither the script's PATH (its
`runtimeInputs`) nor the unit's default PATH (coreutils, findutils, grep, sed, systemd): the lookup
was always empty, so the unsealed PSK never became a NetworkManager profile. shellcheck cannot see
a missing command, and the VM had no radio, so nothing exercised that branch. Two further defects
sat behind it: the interface was sampled once although a WiFi driver binds its firmware
asynchronously (on that laptop the netdev appears 2 s after the probe, NetworkManager's device
3.6 s after that), and the profile was only written if an interface had been seen.

Now the script uses no `awk`, and a `tools` check resolves every command it calls, so a missing
one is a named failure. The profile is installed as soon as the credential is unsealed. The radio
gets its own bounded wait (`wifi.interfaceWaitSec`), and the connection is activated explicitly
and retried within `wifi.connectTimeoutSec`. Three checks report the three steps:
`wifi_credential`, `wifi_interface` and `wifi_connect`. When no usable radio appears,
`wifi_interface` carries the evidence: the wireless PCI functions and their driver binding, the
wireless modules, rfkill, NetworkManager's view and the last wireless kernel messages. The WiFi
checks run when this host's ESP carries the credential directory, which the reconciler creates
only where it seals; a host without it skips them, whatever radios it has. The VM test has no
wired NIC and gets two `mac80211_hwsim` radios 8 s after the credential was sealed. One of them is
a hostapd access point with the sealed PSK and DHCP, so the network check passes only over WiFi.

## Self-test fail-safe

Every way out of a self-test boot leaves a result and a reboot, with no human:

| What goes wrong | What ends the boot | What is recorded |
|---|---|---|
| a check fails | the self-test itself | the result, `passed=false` |
| hang or crash after the self-test started | stage-2 deadline (`timeoutSec`, 240 s after boot) | the "started, not finished" result written first, then the deadline's result with every check recorded so far and `completed: false` |
| hang before the self-test starts | stage-2 deadline (its timer starts at sysinit) | the deadline's result, `completed: false` |
| hang in the initrd | stage-1 deadline, SysRq b | the main's arm tool: the one-shot was consumed but the release's result is unchanged, so it writes a synthetic failed result |
| reboot(2) hangs in a driver's shutdown hook | a detached SysRq b after `rebootBackstopSec` (30 s) | already written |
| kernel panic | `panic=10` on the self-test UKI's command line | started record, or the arm tool's synthetic result |
| hard lockup | the hardware watchdog (`systemd.watchdog_sec=60`, the Intel TCO on laptops) | as above |

The boot's journal (kernel messages included, at most `evidenceLogBytes`) is written next to the
JSON as `<release>.log`, so the next failure is diagnosable from the ESP; logs of other releases
are removed. The self-test's command line lives in `lib/selftest-kernel-params.nix`, shared by
`mkRelease` and the VM test. The VM test's third boot holds the self-test before it starts and
asserts that the deadline alone writes the failed result and resets the VM. Its first boot asserts
that PID 1 armed the emulated i6300esb watchdog even though the watchdog's driver loaded after
PID 1 started.

## Firmware: curated, not the whole redistributable set

`hardware.enableRedistributableFirmware = true` hands the kernel the entire upstream
`linux-firmware` package — every vendor's blobs, for hardware a given rescue will never see.
Inside an image sized to a small, fixed slot, that is not a rounding error; it is the largest
single thing in the closure after the toplevel itself. `lib/firmware.nix` curates instead: a
reviewable list of whole top-level vendor subtrees (the same shape nixfs keeps its own
filesystem/tool catalogue as data), copied out of the upstream package via
`hardware.enableRedistributableFirmware = false` plus `hardware.firmware = [ (curated
derivation) ]`.

Three traps, each verified against a real build, not assumed:

- **The flat-name trap.** A driver requests firmware by a flat name
  (`iwlwifi-so-a0-gf-a0-89.ucode`), never by its vendor-directory path. Upstream satisfies that
  with a symlink sitting at the *top* of the firmware tree, pointing into the vendor directory
  where the real bytes live. Copying the vendor directory copies the bytes; it does not copy the
  sibling symlink that makes them reachable by the name the kernel actually asks for. The fix
  resolves every top-level symlink whose target falls under a selected subtree and recreates it,
  rather than hand-listing glob patterns that would silently miss whichever name someone didn't
  think to type.
- **The partial-vendor-directory trap.** Never trim inside a subtree once it is selected. A vendor
  directory is one hardware generation's firmware next to the next generation's; a partially
  curated directory looks identical to a complete one until the day a device stops binding, which
  is the exact failure curation exists to prevent.
- **The cross-vendor-symlink trap.** A selected directory's own internal symlinks are not
  guaranteed to stay inside it — some OEM-branded firmware is a re-badge of a blob filed under a
  different, unselected vendor directory entirely. Copying the selected directory whole still
  copies that symlink, now pointing at nothing. The fix is general rather than a per-case
  exception: any symlink that copies dangling gets dereferenced against the full, uncurated source
  tree instead, which always resolves.

## Size is a build-time gate, not a `dd`-time surprise

`checks/rescue-image-fits-slot.nix` builds the real
squashfs from the generic example closure, using the module's exact `mksquashfs` invocation, and
fails the *derivation* the moment that image would not fit its declared slot. An image that grows
too fat to ship becomes a build failure here, long before anyone reaches for a `dd`.

`mkReconciler` repeats the capacity check against the selected live slot before writing and then
hashes the bytes back from the device.

## Headless and graphical, from one closure

Every consumer boots to `multi-user.target`; sshd comes up only with a valid device credential. A graphical
session is raised on demand at the console, never automatically. This
project's own module never names a compositor — `nixrescue.gui.package` is a
bare package pointer, resolved with `lib.getExe`, and `null` means
headless-only. Which compositor to point it at stays the consumer's own
choice; nothing about the module changed to let `examples/rescue` make one.

`examples/rescue` makes that generic example choice through the same pointer:
[nixscroll](https://github.com/corbet-nix/nixscroll-corbet-ch)'s `scroll`
compositor plus a plain terminal (`foot`). The build-time size gate, rather
than a production measurement copied into documentation, proves that the
chosen example still fits its declared illustrative budget. The example
fills no other desktop role; a real composition chooses its own payload and
budget privately.

## Testing philosophy — and its one honest gap

A `pkgs.testers.nixosTest` VM proves the software: it boots, the toolchain
is really there, a synthetic broken disk really gets found, unlocked and
read, materialisation really writes real bytes to a real block device. What
it cannot prove is firmware binding — no VM has a real GPU or a real radio
to bind against, so a curated firmware set that boots clean in QEMU can still
fail to bind a real device on real hardware. That risk is closed with one
supervised human boot per physical target at first install, confirming the
hardware that actually matters comes up; everything after that first boot is
automated.
