# modules/rescue-system.nix
# SPDX-License-Identifier: MIT
#
# THE RESCUE SYSTEM: everything that makes the rescue a rescue and knows nothing about the
# medium it boots from. It is the medium-agnostic half of a rescue -- the slot release, the
# hybrid live ISO and a netboot UKI all import it -- so the vault unlock, the credentials, the
# network, the drivers, the debug capture and the size trims exist exactly once.
#
# What stays out of this module, because it is slot machinery and meaningless outside a slot:
# the `nixrescue.*` options (including the TPM2 host-key gate), the slot resolver, the boot
# diagnosis and the slot-fit gate -- see modules/nixrescue.nix, modules/overlay-store.nix and
# modules/selftest.nix. A slot wrapper may add slot-only ordering on top of the units defined
# here (for example keeping the vault prompt away from an unattended self-test boot).
#
# Every fleet-specific fact is a consumer value under `nixrescue.system.*` -- the operator
# user name, the admin SSH keys, the sops bundle, the mesh package and node registry, the
# console keymap -- supplied by the consumer's own values file. Nothing private is baked in:
#
#   boot  : nixrescue-unlock asks the vault passphrase at the console (systemd-ask-password),
#           opens the vault read-only by partlabel `nixvault`, takes the machine's sops age
#           key from it (sopsAgeKeys/), decrypts the bundle and installs the operator's
#           password hash (chpasswd -e), the WiFi profiles (NetworkManager, in /run) and, if
#           the vault carries it, the machine's own SSH host key. Three tries; then a clear
#           message and the rescue stays reachable by SSH key.
#   secret: ONE passphrase, typed ONCE ("you only enter this secret once for account and disks
#           and it gets cached in a safe manner"). The answer to the vault prompt is kept in
#           the KERNEL KEYRING only -- root's user keyring, description `cryptsetup` (the name
#           systemd-cryptsetup's own password cache uses) -- and every later disk unlock reads
#           it from there. It is never written to disk, never put in the journal and never
#           passed in argv; see the THREAT MODEL at the `keyringPrelude` binding.
#           `rescue-unlock-disks` opens every other LUKS partition with it (read-write,
#           mounts nothing), `rescue-forget` drops it.
#   login : root stays locked, no autologin, no root over SSH. The operator (wheel, sudo
#           without password): console and SSH password after the vault opened -- the SAME
#           passphrase, installed as the bundle's hash; the operator SSH keys always.
#   net   : NetworkManager, DHCP on every wired/USB-Ethernet interface by default, WiFi from
#           the bundle, in bundle order (the first SSID gets the highest autoconnect priority,
#           so the rescue joins the preferred network whenever it is in range).
#   mesh  : once the vault is open, nixrescue-mesh starts the Yggdrasil-ng node with the
#           MACHINE'S OWN key from the vault (overlayIdentity/yggdrasil-ng/identity.toml) and
#           the declared configuration of that key (baked in for every registry host, chosen
#           by public key), so the machine is reachable over the mesh as it is on the LAN.
#           No key in the vault: LAN only.
#   disks : ZFS module and tools; nothing is imported, unlocked or mounted automatically.
#           `rescue-unlock-disks` is the one explicit step, and it only maps the LUKS
#           containers (mounting stays a human decision).
#
{ config, lib, pkgs, ... }:

let
  cfg = config.nixrescue.system;

  operator = cfg.operatorUser;
  vaultEnabled = cfg.bundle != null;
  meshEnabled = cfg.meshPackage != null;
  vaultMapping = "nixrescue-vault";
  stateDir = "/run/nixrescue";

  # --- the ONE passphrase, entered once and cached in the kernel keyring only ------------------
  # `passphraseKeyTimeoutSec` (option `nixrescue.system.passphraseKeyTimeoutSec`, default
  # 4 h) is a full repair session; afterwards the kernel invalidates the key and the next
  # unlock asks again.
  # The description systemd-cryptsetup's own password cache uses, so a later systemd prompt
  # (`--accept-cached`) can find the same key instead of asking the operator a second time.
  passphraseKeyDescription = "cryptsetup";

  # THREAT MODEL -- what the keyring cache is, and what it is not:
  #   * RAM only. A `user` key lives in kernel memory: it is not written to any filesystem and
  #     disappears on reboot. It is the only copy of the plaintext on the running system --
  #     the bundle carries a yescrypt HASH for the operator, never the password.
  #   * Bounded. The key is created with `passphraseKeyTimeoutSec` (4 h by default) and the
  #     kernel invalidates it then; a rescue left running on a bench does not keep the secret
  #     overnight. `rescue-forget` drops it at any time.
  #   * Root only. The key sits in root's user keyring (@u). The operator reaches it only
  #     through `sudo` (passwordless for wheel, by design); root has no login of its own --
  #     it is locked over SSH and by password.
  #   * Never in argv, never in a file, never in the journal. systemd-ask-password writes the
  #     typed line on stdout; it goes through a pipe into `keyctl padd` and out again through
  #     `keyctl pipe` into cryptsetup's stdin (`--key-file -`). No prompt answer is echoed,
  #     no `set -x`, and the scripts never print the value.
  #   * Physical access wins. Whoever holds the console of an unlocked, running rescue can
  #     already read every opened disk (and use sudo); the cache does not widen that. It is
  #     the reason a rescue's trust boundary is physical access -- see
  #     boot.initrd.systemd.emergencyAccess below.
  #   * Scope. Only LUKS passphrases go through it, and only while the vault session lives:
  #     the disks stay LUKS-locked after a reboot, the vault re-opens read-only, and the
  #     account password is installed from the bundle each boot.
  keyringPrelude = ''
    keydesc="${passphraseKeyDescription}"

    # Prints the id of the cached passphrase. The kernel itself enforces the timeout: an
    # expired key is revoked and disappears from the keyring, so a successful search is
    # exactly "a live cached passphrase exists". (`keyctl timeout <key>` only SETS a timeout;
    # keyutils 1.6.3 has no getter -- reading the remaining time is /proc/keys' job.)
    cached_key_id() {
      keyctl search @u user "$keydesc" 2>/dev/null
    }

    # Reads one line (systemd-ask-password's stdout) and puts it straight into root's user
    # keyring, with the module's timeout.
    #
    # The three keyctl steps are not decoration -- the kernel's default ACL for a user key is
    # possessor=all, owner=view only, so a key simply padd'ed into @u can be SEEN by a later
    # process but neither read, re-timed nor revoked by it (`keyctl pipe` -> EACCES,
    # `keyctl timeout`/`setperm`/`revoke` -> EPERM). Possession comes only from the caller's
    # thread/process/session keyring chain, never from @u. So: create the key in a fresh
    # session keyring (possessed -> the ACL and the timeout can be set), widen the owner
    # class so any root process can read and expire it, then publish it in @u. The group and
    # other classes stay 0, so the operator (a normal user) cannot read it without sudo --
    # the same boundary as before.
    #
    # The value lives in a shell local for the duration of one `printf | keyctl` pipe and is
    # cleared afterwards; it is never an argv item and never a file.
    cache_passphrase() { # cache_passphrase <timeout-seconds>
      local pw id
      IFS= read -r pw || return 1
      [ -n "$pw" ] || return 1
      keyctl new_session >/dev/null 2>&1 || true
      if ! printf '%s' "$pw" | keyctl padd user "$keydesc" @s >/dev/null; then
        pw=""
        return 1
      fi
      pw=""
      id=$(keyctl search @s user "$keydesc") || return 1
      keyctl setperm "$id" 0x3f3f0000 >/dev/null || return 1
      if ! keyctl timeout "$id" "$1" >/dev/null; then
        keyctl unlink "$id" @s >/dev/null 2>&1 || true
        return 1
      fi
      keyctl link "$id" @u >/dev/null || return 1
      keyctl unlink "$id" @s >/dev/null 2>&1 || true
    }

    # Drops the cached passphrase. `keyctl purge` defaults to the SESSION keyring and
    # therefore misses @u; the explicit unlink is what actually removes the only reference,
    # after which the kernel frees the payload.
    drop_cached_key() {
      local id
      id=$(cached_key_id) || return 0
      keyctl revoke "$id" >/dev/null 2>&1 || true
      keyctl unlink "$id" @u >/dev/null 2>&1 || true
    }
  '';

  # Opens the vault itself: asks the passphrase once, caches it in the kernel keyring (see the
  # THREAT MODEL above), opens the device read-only and mounts it. The passphrase it asks for
  # is reused for the data disks by `rescue-unlock-disks`.
  openVaultScript = pkgs.writeShellApplication {
    name = "nixrescue-open-vault";
    runtimeInputs = [ pkgs.cryptsetup pkgs.util-linux pkgs.systemd pkgs.coreutils pkgs.keyutils ];
    text = ''
      ${keyringPrelude}

      device="${cfg.vaultDevice}"
      mapping="${vaultMapping}"
      mountpoint="${cfg.vaultMount}"
      prompt_timeout=${toString cfg.vaultTimeoutSec}
      key_timeout=${toString cfg.passphraseKeyTimeoutSec}

      if [ -e "/dev/mapper/$mapping" ]; then
        echo "nixrescue-open-vault: $mapping is already open" >&2
      else
        id=$(cached_key_id) || true
        if [ -z "''${id:-}" ]; then
          echo "nixrescue: passphrase (one prompt; cached in the kernel keyring for $(( key_timeout / 3600 )) h)" >&2
          # A stale or wrong key from an earlier attempt must not shadow the answer: start clean.
          drop_cached_key
          if ! systemd-ask-password --timeout="$prompt_timeout" "Vault passphrase for $device: " | cache_passphrase "$key_timeout"; then
            echo "nixrescue: no passphrase was entered (or it could not be cached in the kernel keyring)" >&2
            exit 1
          fi
          if ! id=$(cached_key_id); then
            echo "nixrescue: the passphrase could not be cached in the kernel keyring" >&2
            exit 1
          fi
        fi
        # cryptsetup reads the passphrase from stdin: no argv item, no file, no journal line.
        if ! keyctl pipe "$id" | cryptsetup open --key-file - "$device" "$mapping"; then
          # Never retry a passphrase that did not open the vault: dropping it makes the next try prompt again.
          drop_cached_key
          echo "nixrescue: the passphrase did not open $device" >&2
          exit 1
        fi
      fi

      mkdir -p "$mountpoint"
      mountpoint -q "$mountpoint" || mount -o ro "/dev/mapper/$mapping" "$mountpoint"
      echo "nixrescue-open-vault: vault mounted read-only at $mountpoint"
    '';
  };

  # Opens every LUKS partition the rescue can see, with the passphrase cached by the vault
  # prompt. Nothing is mounted: a repair is a human decision, and a half-mounted pool can be
  # worse than a closed one. The vault itself stays as it is (open read-only).
  unlockDisksScript = pkgs.writeShellApplication {
    name = "rescue-unlock-disks";
    runtimeInputs = [ pkgs.cryptsetup pkgs.util-linux pkgs.coreutils pkgs.keyutils pkgs.gnugrep ];
    text = ''
      ${keyringPrelude}

      vault="${cfg.vaultDevice}"
      key_timeout_label="$(( ${toString cfg.passphraseKeyTimeoutSec} / 3600 )) h"

      if ! id=$(cached_key_id); then
        echo "rescue-unlock-disks: there is no cached passphrase right now." >&2
        echo "rescue-unlock-disks: run nixrescue-unlock first (it asks once and caches the key for $key_timeout_label), or type the" >&2
        echo "rescue-unlock-disks: passphrase yourself with: cryptsetup open /dev/disk/by-partlabel/<label> <name>" >&2
        exit 1
      fi

      vault_target=$(readlink -f "$vault" 2>/dev/null || true)
      opened=0
      for link in /dev/disk/by-partlabel/*; do
        [ -e "$link" ] || continue
        target=$(readlink -f "$link")
        [ "$target" = "$vault_target" ] && { echo "rescue-unlock-disks: $(basename "$link"): the vault, already open read-only"; continue; }
        [ "$(blkid -p -o value -s TYPE "$target" 2>/dev/null || true)" = "crypto_LUKS" ] || continue
        label=$(basename "$link")
        name=$(printf '%s' "$label" | tr -c 'A-Za-z0-9+_.-' '-')
        if [ -e "/dev/mapper/$name" ]; then
          echo "rescue-unlock-disks: $label is already mapped at /dev/mapper/$name"
          continue
        fi
        echo "rescue-unlock-disks: $label -> /dev/mapper/$name (read-write, not mounted)"
        keyctl pipe "$id" | cryptsetup open --key-file - "$target" "$name"
        opened=$((opened + 1))
      done
      echo "rescue-unlock-disks: $opened LUKS partition(s) opened read-write; nothing was mounted."
    '';
  };

  # Drops the cached passphrase (and thereby every later passwordless unlock). Already-open
  # disks stay open.
  forgetScript = pkgs.writeShellApplication {
    name = "rescue-forget";
    runtimeInputs = [ pkgs.keyutils pkgs.coreutils ];
    text = ''
      ${keyringPrelude}
      id=$(cached_key_id) || true
      if [ -z "''${id:-}" ]; then
        echo "rescue-forget: no cached passphrase." >&2
        exit 0
      fi
      keyctl revoke "$id" >/dev/null 2>&1 || true
      keyctl unlink "$id" @u >/dev/null 2>&1 || true
      if cached_key_id >/dev/null 2>&1; then
        echo "rescue-forget: the cached passphrase is still in the keyring." >&2
        exit 1
      fi
      echo "rescue-forget: the cached passphrase is gone; open disks stay open, the next unlock asks again." >&2
    '';
  };

  # --- the mesh node: the rescue joins the Yggdrasil-ng mesh AS THE MACHINE ITSELF -------------
  # ONE image for every machine, so the per-machine mesh configuration cannot be baked in as
  # "the" configuration. It is baked in for ALL machines instead, keyed by the node's PUBLIC
  # key: one declared-config TOML per mesh host of the registry (the consumer's `meshNodes`
  # option; public data only -- peers, public keys, addresses, no private key). The machine's
  # private key is the only per-machine secret and travels in the vault (category
  # `overlayIdentity`, directory `yggdrasil-ng/`). `nixrescue-mesh` derives the public key
  # from it, picks the matching file, prepends the key (exactly as a normal mesh module's
  # start script does) and starts the daemon. One mesh node per host: the rescue and the
  # normal system never run at the same time, so they share the key.
  # The rendering below mirrors a mesh module's `declaredAttrs` (peers, listen, allowed keys,
  # interface, MTU, no multicast, admin socket, tunnel routing); a new option there that a
  # rescue needs has to be mirrored here.
  # Which routes and listeners of a node's declared configuration survive into the rescue is
  # the consumer's policy, as extended regular expressions in `meshRoutes` / `meshListeners`
  # (a route or listener is kept when any pattern matches it). The default, both empty, keeps
  # nothing: no tunnel routes are installed and no declared listener is bound, so the rescue
  # only dials its peers from whatever LAN address DHCP gave it -- the LAN-only behaviour.
  meshTomlFormat = pkgs.formats.toml { };
  matchesAny = patterns: s: lib.any (p: builtins.match p s != null) patterns;
  meshRouteKeep = routes: lib.filter (r: matchesAny cfg.meshRoutes r) routes;
  meshListenOf = hc: lib.filter (u: matchesAny cfg.meshListeners u) (hc.listen or [ ]);
  meshDeclared = hc:
    let
      ckr = hc.ckr or { };
      ckrAddresses = meshRouteKeep (ckr.addresses or [ ]);
      ckrSubnets = lib.filterAttrs (_: v: v != [ ]) (lib.mapAttrs (_: meshRouteKeep) (ckr.remoteSubnets or { }));
    in
    {
      peers = hc.peers or [ ];
      listen = meshListenOf hc;
      allowed_public_keys = hc.allowedPublicKeys or [ ];
      if_name = "ygg";
      if_mtu = 65535;
      multicast_interfaces = [ ];
      admin_listen = "unix:///run/yggdrasil-ng/admin.sock";
    }
    // lib.optionalAttrs ((ckr.enable or false) && (ckrAddresses != [ ] || ckrSubnets != { })) {
      tunnel_routing = {
        enable = true;
        yggdrasil_routing = true;
        install_system_routes = true;
        ip_addresses = ckrAddresses;
        remote_subnets = ckrSubnets;
      };
    };
  # key (hex public key) -> the host's registry node; a node without a declared key cannot be
  # matched and is left out. `extraMeshNodes` is merged over `meshNodes` (same key wins).
  meshNodesByKey =
    lib.listToAttrs (map (hc: lib.nameValuePair hc.expectedPublicKey hc)
      (lib.filter (hc: (hc.enable or true) && (hc.expectedPublicKey or null) != null)
        (lib.attrValues (cfg.meshNodes // cfg.extraMeshNodes))));
  meshConfigs = pkgs.linkFarm "nixrescue-mesh-configs"
    (lib.mapAttrsToList (k: hc: { name = "${k}.toml"; path = meshTomlFormat.generate "${k}.toml" (meshDeclared hc); }) meshNodesByKey);
  # the TCP ports a mesh node of the registry listens on (every host dials the same port):
  # opened like a normal mesh configuration opens them
  meshListenPorts = lib.unique (lib.concatMap
    (hc: lib.concatMap (u: let m = builtins.match "(tcp|tls|ws|wss)://.*:([0-9]+)(/.*)?" u; in lib.optional (m != null) (lib.toInt (builtins.elemAt m 1))) (meshListenOf hc))
    (lib.attrValues meshNodesByKey));
  meshScript = pkgs.writeShellApplication {
    name = "nixrescue-mesh";
    runtimeInputs = [ pkgs.coreutils pkgs.gnugrep pkgs.gnused pkgs.systemd ];
    text = ''
      id=${cfg.vaultMount}/overlayIdentity/yggdrasil-ng/identity.toml
      notjoined() {
        echo "nixrescue: the mesh was NOT joined: $1." >&2
        echo "nixrescue: the rescue is reachable on the LAN by SSH key only." >&2
        exit 0
      }
      [ -r "$id" ] || notjoined "the vault carries no mesh identity (overlayIdentity/yggdrasil-ng/identity.toml)"
      key=$(grep -m1 '^private_key' "$id" || true)
      priv=$(printf '%s' "$key" | sed -n 's/.*"\(.*\)".*/\1/p')
      [ "$(printf '%s' "$priv" | wc -c)" -eq 128 ] || notjoined "the mesh identity in the vault is not a node key"
      pub=$(printf '%s' "$priv" | cut -c65-128)
      cfg=${meshConfigs}/$pub.toml
      [ -r "$cfg" ] || notjoined "this image holds no mesh configuration for the node key $pub (the registry changed after the image was built)"
      umask 077
      install -d -m 0700 ${stateDir}/mesh
      { echo "$key"; cat "$cfg"; } > ${stateDir}/mesh/node.toml
      systemctl restart yggdrasil-ng.service || notjoined "the mesh daemon did not start (systemctl status yggdrasil-ng)"
      echo "nixrescue: mesh node $pub started with the machine's own key; ssh ${operator}@<mesh address> works from the mesh." >&2
    '';
  };

  # The boot-time unlock: vault, credentials and (when composed) the mesh. Only rendered
  # when a bundle is configured -- without one there is nothing to decrypt and no keyring
  # session to open.
  unlockScript = pkgs.writeShellApplication {
    name = "nixrescue-unlock";
    runtimeInputs = [ pkgs.coreutils pkgs.findutils pkgs.gnugrep pkgs.jq pkgs.sops pkgs.shadow pkgs.openssh pkgs.networkmanager pkgs.systemd pkgs.util-linux pkgs.cryptsetup pkgs.keyutils ]
      ++ lib.optional meshEnabled meshScript;
    text = ''
      bundle=/etc/nixrescue/bundle.sops.yaml
      tries=''${NIXRESCUE_TRIES:-3}
      mkdir -p ${stateDir}
      chmod 0700 ${stateDir}

      if ! udevadm settle --timeout=20 2>/dev/null; then :; fi
      if [ ! -e ${cfg.vaultDevice} ]; then
        echo "nixrescue: no vault partition (${cfg.vaultDevice}) found: no credentials are available." >&2
        echo "nixrescue: SSH with an operator key still works (${operator}); console login stays locked." >&2
        exit 0
      fi

      n=0
      until mountpoint -q ${cfg.vaultMount}; do
        n=$((n + 1))
        echo "nixrescue: vault passphrase, try $n of $tries" >&2
        # by absolute path: this script's PATH holds only its runtimeInputs
        if /run/current-system/sw/bin/nixrescue-open-vault; then break; fi
        sleep 2
        if [ "$n" -ge "$tries" ]; then
          echo "nixrescue: the vault stayed closed. Console login is locked (${operator} has no password yet)." >&2
          echo "nixrescue: from another machine: ssh with an operator key, then run: nixrescue-unlock" >&2
          exit 0
        fi
      done

      # The passphrase lives in the kernel keyring now (see the THREAT MODEL above): the
      # operator never types it again for the data disks or the account.
      echo "nixrescue: passphrase cached in the kernel keyring for $(( ${toString cfg.passphraseKeyTimeoutSec} / 3600 )) h." >&2
      echo "nixrescue: rescue-unlock-disks opens the LUKS data disks with it; rescue-forget drops the key." >&2
      ${lib.optionalString meshEnabled ''
        # the mesh first: it needs only the machine's node key from the vault, not the
        # bundle, so a bundle that does not decrypt must not cost the machine its way in
        # from outside the house
        nixrescue-mesh
      ''}
      keys=${stateDir}/age.keys
      json=${stateDir}/bundle.json
      cleanup() { rm -f "$keys" "$json"; }
      trap cleanup EXIT
      : > "$keys"; chmod 0600 "$keys"
      find ${cfg.vaultMount}/sopsAgeKeys -type f -exec cat {} + >> "$keys" 2>/dev/null || true
      if [ ! -s "$keys" ]; then
        echo "nixrescue: the vault holds no sops age key (sopsAgeKeys/); no credentials installed." >&2
        exit 0
      fi
      umask 077
      if ! SOPS_AGE_KEY_FILE="$keys" sops decrypt --output-type json "$bundle" > "$json" 2>/dev/null; then
        echo "nixrescue: the bundle does not decrypt with this vault's age key; no credentials installed." >&2
        exit 0
      fi

      # The bundle's password-hash field is derived from the operator name:
      # `<operator>_password_hash` (see "Rescue system" in the README).
      hash=$(jq -r '."${operator}_password_hash" // empty' "$json")
      if [ -n "$hash" ]; then
        printf '${operator}:%s\n' "$hash" | chpasswd -e
        echo "nixrescue: ${operator} can log in with the password." >&2
      fi

      i=0
      install -d -m 0700 /run/NetworkManager/system-connections
      while IFS=$'\t' read -r ssid psk; do
        [ -n "$ssid" ] || continue
        # Priority from the bundle order: the FIRST SSID gets the highest autoconnect priority,
        # so the rescue joins the preferred network whenever it is in range and only falls
        # back to later ones when it is not. NetworkManager connects to the
        # highest-priority profile it can see; it never prefers a fallback network just
        # because it answers first.
        priority=$(( 100 - i ))
        f=/run/NetworkManager/system-connections/nixrescue-wifi-$i.nmconnection
        {
          printf '[connection]\nid=%s\ntype=wifi\nautoconnect=true\nautoconnect-priority=%s\n\n' "$ssid" "$priority"
          printf '[wifi]\nmode=infrastructure\nssid=%s\n\n' "$ssid"
          printf '[wifi-security]\nkey-mgmt=wpa-psk\npsk=%s\n\n' "$psk"
          printf '[ipv4]\nmethod=auto\n\n[ipv6]\nmethod=auto\n'
        } > "$f"
        chmod 0600 "$f"
        i=$((i + 1))
      done < <(jq -r '.wifi[]? | [.ssid, .psk] | @tsv' "$json")
      if [ "$i" -gt 0 ]; then
        nmcli connection reload || true
        echo "nixrescue: $i WiFi profile(s) installed." >&2
      fi

      hostkey=$(find ${cfg.vaultMount} -type f -name ssh_host_ed25519_key 2>/dev/null | head -n1 || true)
      if [ -n "$hostkey" ]; then
        install -m 0600 "$hostkey" /etc/ssh/ssh_host_ed25519_key
        ssh-keygen -y -f /etc/ssh/ssh_host_ed25519_key > /etc/ssh/ssh_host_ed25519_key.pub
        systemctl restart sshd.service || true
        echo "nixrescue: SSH host key of the machine installed." >&2
      fi
    '';
  };

  # A consumer's registry node (for example a mesh registry's rendered host configuration)
  # is a plain attrset: `enable`, `expectedPublicKey`, `peers`, `listen`,
  # `allowedPublicKeys` and an optional `ckr` (`enable`, `addresses`, `remoteSubnets`).
  # The rendering in `meshDeclared` defaults every field it reads, so unknown registry
  # fields are accepted and ignored.
  meshNodeType = lib.types.attrs;
in
{
  options.nixrescue.system = {
    operatorUser = lib.mkOption {
      type = lib.types.strMatching "[a-z_][a-z0-9_-]*";
      description = ''
        The rescue operator's user name: the wheel account with sudo without password, the
        admin SSH keys and (after the vault opens) the bundle's password hash. Required --
        there is no default, because the name is the consumer's identity choice, never this
        module's. The bundle field is derived from it as `<operator>_password_hash`.
      '';
    };

    adminSshKeys = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Operator PUBLIC SSH keys, installed for the operator account (never for root). Empty
        means console-only until the vault brings up a password.
      '';
    };

    bundle = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        The sops-encrypted credential bundle (ciphertext only in the image): the operator's
        password-hash field and the WiFi profiles, decrypted at boot with an age key from
        the vault. `null`, the default, means no vault session is composed at all -- no
        unlock prompt, no bundle handling, no keyring cache -- and networking is left to
        the consumer.
      '';
    };

    vaultDevice = lib.mkOption {
      type = lib.types.str;
      default = "/dev/disk/by-partlabel/nixvault";
      description = ''
        Block device opened (read-only) as the vault, by partlabel by default. An absolute
        `/dev/` path; a by-id or by-partlabel symlink is fine.
      '';
    };

    vaultMount = lib.mkOption {
      type = lib.types.str;
      default = "/run/nixrescue/vault";
      description = "Where the vault is mounted read-only while the rescue runs.";
    };

    vaultTimeoutSec = lib.mkOption {
      type = lib.types.ints.positive;
      default = 600;
      description = "Seconds the vault passphrase prompt waits before giving up (`systemd-ask-password --timeout`).";
    };

    passphraseKeyTimeoutSec = lib.mkOption {
      type = lib.types.ints.positive;
      default = 14400;
      description = ''
        Seconds the typed vault passphrase stays in the kernel keyring
        (`nixrescue.system.passphraseKeyTimeoutSec`, 4 h by default -- a full repair
        session). The kernel invalidates the key at expiry; `rescue-forget` drops it sooner.
      '';
    };

    meshPackage = lib.mkOption {
      type = lib.types.nullOr lib.types.package;
      default = null;
      description = ''
        The mesh daemon package (Yggdrasil-ng) the rescue starts once the vault carries the
        machine's own node key. `null`, the default, disables the mesh entirely: no mesh
        unit, no tunnel kernel module, no listener ports -- the rescue is LAN-only.
      '';
    };

    meshNodes = lib.mkOption {
      type = lib.types.attrsOf meshNodeType;
      default = { };
      description = ''
        The mesh node registry baked into the image: one declared configuration per host,
        keyed by the node's declared public key, chosen at boot by the vault identity's key.
        Public data only (peers, public keys, addresses) -- never a private key. A consumer
        whose registry already renders host configurations in this shape passes it whole.
      '';
    };

    extraMeshNodes = lib.mkOption {
      type = lib.types.attrsOf meshNodeType;
      default = { };
      description = ''
        Additional mesh nodes merged over `meshNodes` (same declared key wins) -- for test
        images that must carry a node's configuration the registry does not declare.
      '';
    };

    meshRoutes = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Extended regular expressions naming the tunnel routes the rescue keeps from a
        node's declared crypto-key routing (its own addresses and its remote subnets): a
        route is installed when any pattern matches it. The empty default installs none --
        the rescue joins no routed ranges and stays LAN-only.
      '';
    };

    meshListeners = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Extended regular expressions naming the declared mesh listeners the rescue binds: a
        listener is kept when any pattern matches it. The empty default binds none -- the
        rescue only dials its peers from whatever address DHCP gave it.
      '';
    };

    curatedFirmware = lib.mkOption {
      type = lib.types.nullOr lib.types.package;
      default = null;
      description = ''
        Curated firmware package wired to `hardware.firmware` (with the wireless regulatory
        database) when set. `hardware.enableRedistributableFirmware` is deliberately left to
        the consumer/example, which sets it `false` so this list is the whole firmware set.
        `null`, the default, leaves `hardware.firmware` untouched.
      '';
    };

    consoleKeyMap = lib.mkOption {
      type = lib.types.str;
      default = "us";
      description = ''
        Console keymap (`console.keyMap`). The neutral default is `us`; a consumer whose
        operators work on another layout sets its own here.
      '';
    };

    supportedLocales = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "en_US.UTF-8/UTF-8" ];
      description = ''
        Locales generated for this rescue (`i18n.supportedLocales`): English for logs by
        default. A consumer adds its operators' locales here.
      '';
    };
  };

  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = operator != "root";
          message = "nixrescue.system.operatorUser must not be \"root\": the rescue's operator is a wheel account, root stays locked.";
        }
        {
          assertion = lib.hasPrefix "/dev/" cfg.vaultDevice;
          message = ''
            nixrescue.system.vaultDevice must be an absolute /dev path (a by-id or
            by-partlabel symlink under /dev is fine) -- got: ${cfg.vaultDevice}
          '';
        }
      ];

      # --- accounts: root locked, the operator with sudo; the password arrives from the vault ----
      users.mutableUsers = true;
      users.users.root.hashedPassword = "!";
      users.groups.${operator} = { };
      users.users.${operator} = {
        isNormalUser = true;
        group = operator;
        extraGroups = [ "wheel" ];
        hashedPassword = "!";
        openssh.authorizedKeys.keys = cfg.adminSshKeys;
      };
      # the operator works with sudo after the key login, as on a normal machine
      security.sudo.wheelNeedsPassword = false;
      # the operator keys live on the operator; root has no SSH access at all
      users.users.root.openssh.authorizedKeys.keys = lib.mkForce [ ];

      # --- SSH: operator keys for everyone allowed, the password only for the operator -------
      # NixOS turns the PAM unix auth of sshd OFF when the global PasswordAuthentication and
      # KbdInteractiveAuthentication are both false ("PAM: Authentication failure", /etc/pam.d/sshd
      # had only pam_deny). So they are on globally and switched off for everybody but the
      # operator in a Match block. `services.openssh.enable` is only `mkDefault`: a consumer
      # composing this module under the slot module's own key gate keeps that gate's say over
      # whether sshd runs at all (the slot wrapper opts in explicitly there).
      services.openssh.enable = lib.mkDefault true;
      services.openssh.settings = {
        PermitRootLogin = "no";
        PasswordAuthentication = true;
        KbdInteractiveAuthentication = true;
      };
      services.openssh.extraConfig = ''
        Match User *,!${operator}
          PasswordAuthentication no
          KbdInteractiveAuthentication no
      '';

      # --- console --------------------------------------------------------------------------------
      console.keyMap = cfg.consoleKeyMap;
      boot.consoleLogLevel = 5;

      # --- network: NetworkManager, DHCP on every wired interface, WiFi profiles from the bundle --
      # Only with a bundle: without one there are no WiFi profiles to install, and the
      # consumer keeps full ownership of networking (the generic example is console-only).
      networking.useDHCP = lib.mkIf vaultEnabled (lib.mkForce false);
      networking.dhcpcd.enable = lib.mkIf vaultEnabled (lib.mkForce false);
      networking.networkmanager.enable = lib.mkIf vaultEnabled true;
      networking.networkmanager.wifi.backend = lib.mkIf vaultEnabled "wpa_supplicant";
      # the permanent MAC on every interface (the router then gives the address it knows),
      # no random scan MAC
      networking.networkmanager.settings = lib.mkIf vaultEnabled {
        connection = { "wifi.cloned-mac-address" = "permanent"; "ethernet.cloned-mac-address" = "permanent"; };
        device = { "wifi.scan-rand-mac-address" = "no"; };
      };
      systemd.services.NetworkManager-wait-online = lib.mkIf vaultEnabled { enable = false; };
      services.timesyncd.enable = lib.mkIf vaultEnabled true;

      # --- the vault prompt, before the login prompt of tty1 ---------------------------------------
      # cryptsetup on purpose: opening a machine's LUKS data disk by hand (and closing it again)
      # is a core repair action here. Nothing is unlocked automatically -- see the zfs block below.
      environment.etc = lib.mkIf vaultEnabled {
        "nixrescue/bundle.sops.yaml".source = cfg.bundle;
      };
      environment.systemPackages =
        [ pkgs.zfs pkgs.cryptsetup pkgs.keyutils ]
        ++ lib.optionals vaultEnabled [
          openVaultScript
          unlockScript
          unlockDisksScript
          forgetScript
          pkgs.sops
          pkgs.age
          pkgs.jq
        ]
        ++ lib.optional meshEnabled meshScript;

      systemd.services.nixrescue-unlock = lib.mkIf vaultEnabled {
        description = "Open the vault (passphrase at the console) and install the rescue credentials";
        wantedBy = [ "multi-user.target" ];
        wants = [ "NetworkManager.service" ];
        after = [ "NetworkManager.service" "systemd-udev-settle.service" ];
        before = [ "getty@tty1.service" "sshd.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          StandardInput = "tty-force";
          StandardOutput = "tty";
          StandardError = "tty";
          TTYPath = "/dev/tty1";
          TTYReset = true;
          TTYVHangup = true;
          ExecStart = "${unlockScript}/bin/nixrescue-unlock";
        };
      };

      # --- USB sticks: the generic rescue initrd carries xhci/ehci but NOT usb_storage/uas (its
      # slots are NVMe/SATA partitions), so a USB stick (or a vault on one) was invisible to the
      # slot resolver. The stick must appear on any port and any controller.
      boot.initrd.availableKernelModules = [ "usb_storage" "uas" ];

      # --- size: the rescue must fit its slot/ISO, with headroom, forever ---------------------
      # The hard stop is the build-time gate (a consumer's slot-size check); everything below
      # keeps that gate reachable instead of leaving a few MiB of margin. The interface is the
      # text console -- the vault prompt, the login and every log line are on tty1.

      # Firmware: only what the consumer's curated set binds (see the `curatedFirmware`
      # option); `hardware.enableRedistributableFirmware` stays the example's/consumer's.
      hardware.firmware = lib.mkIf (cfg.curatedFirmware != null)
        (lib.mkForce [ cfg.curatedFirmware pkgs.wireless-regdb ]);
      # (the wireless regulatory database above is a few KiB -- without it the kernel falls
      # back to the world domain; it is listed here because the mkForce replaces what
      # `hardware.wirelessRegulatoryDatabase` would add)

      # Documentation outputs are already off in slim examples; also turn off the readers and
      # the cache. Nothing on a rescue console reads a man page.
      documentation.man.enable = false;
      documentation.man.cache.enable = false;
      documentation.info.enable = false;
      documentation.doc.enable = false;
      documentation.dev.enable = false;

      # The locales this rescue speaks (option `supportedLocales`): English for logs by default.
      i18n.supportedLocales = cfg.supportedLocales;

      # NixOS installs perl and rsync on every system: perl (~40 MiB closure) is never run
      # here, rsync is a rescue's own tool.
      environment.defaultPackages = lib.mkForce [ pkgs.rsync ];

      # The system-wide flake registry pins nixpkgs to the exact SOURCE tree (204 MiB of .nix
      # files) and puts it in the closure, only so `nix run nixpkgs#foo` can work offline. A
      # rescue that must fit one slot does not carry a package universe; the option's own
      # documentation names this exact trade-off.
      nixpkgs.flake.setNixPath = false;
      nixpkgs.flake.setFlakeRegistry = false;

      # Nothing on a rescue rebuilds this system. nixos-enter, nixos-install and
      # nixos-generate-config stay: repairing an installed system is exactly what a rescue is for.
      system.tools.nixos-rebuild.enable = false;

      # --- resilience: a rescue that cannot find its medium must still let a human in ----------
      # Physical access to the machine is the only thing this grants: the operator's password
      # and every data disk stay LUKS-locked and closed.
      boot.initrd.systemd.emergencyAccess = true;

      # --- disks: ZFS tools; nothing is imported, unlocked or mounted on its own ----------------
      boot.supportedFilesystems.zfs = true;
      boot.zfs.forceImportRoot = false;
      networking.hostId = "0e5c0e00"; # ZFS wants one; the rescue is generic, pools of other machines are imported with -f

      # --- Murphy's law: the medium must be found on any port and any controller, and a failure
      # must leave evidence that can be read without typing. -----------------------------------
      # Load every host-controller and storage driver EAGERLY (availableKernelModules only loads
      # what udev asks for, too late or never for a USB-C/USB4 port behind the
      # Thunderbolt/Type-C stack of a laptop).
      boot.initrd.kernelModules = [
        "xhci_pci"
        "xhci_hcd"
        "ehci_pci"
        "ohci_pci"
        "uhci_hcd"
        "usb_storage"
        "uas"
        "sd_mod"
        "thunderbolt"
        "typec"
        "typec_ucsi"
        "ucsi_acpi"
        "intel_lpss_pci"
        "nvme"
        "ahci"
        "sdhci_pci"
        "mmc_block"
        "loop"
      ];
      # A USB stick in a Thunderbolt/USB4 dock only appears once the dock is authorised;
      # nothing does that in an initrd. The rescue authorises every Thunderbolt device it sees
      # (physical access is the trust boundary of a rescue anyway). A slot wrapper additionally
      # orders this before the slot resolver.
      boot.initrd.systemd.services.nixrescue-tb-authorize = {
        description = "nixrescue: authorise Thunderbolt/USB4 devices so storage behind them appears";
        unitConfig.DefaultDependencies = false;
        wantedBy = [ "initrd.target" ];
        after = [ "systemd-modules-load.service" ];
        serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
        path = [ pkgs.coreutils ];
        script = ''
          for i in $(seq 1 15); do
            for a in /sys/bus/thunderbolt/devices/*/authorized; do
              [ -w "$a" ] && [ "$(cat "$a" 2>/dev/null)" = 0 ] && echo 1 > "$a" 2>/dev/null && echo "nixrescue: authorised $(dirname "$a")"
            done
            sleep 1
          done
          true
        '';
      };
      # Tools in the initrd's emergency shell (it had bash without grep).
      # The util-linux tools come from the initrd's OWN util-linux
      # (`boot.initrd.systemd.package.util-linux`): a slot release's resolver brings the full
      # util-linux in its unit path, the ISO's copytoram unit the minimal one, and a unit `path`
      # list naming the other flavour makes buildEnv refuse the collision. extraBin is not a
      # unit path, so this does not collide either way; the initrd already carries exactly one
      # flavour.
      boot.initrd.systemd.extraBin = {
        grep = "${pkgs.gnugrep}/bin/grep";
        less = "${pkgs.less}/bin/less";
        lsblk = "${config.boot.initrd.systemd.package.util-linux}/bin/lsblk";
        blkid = "${config.boot.initrd.systemd.package.util-linux}/bin/blkid";
        dmesg = "${config.boot.initrd.systemd.package.util-linux}/bin/dmesg";
        lsusb = "${pkgs.usbutils}/bin/lsusb";
        journalctl = "${pkgs.systemd}/bin/journalctl";
      };

      # --- the DEBUG version: the same image, a second boot entry with the kernel option
      # `nixrescue.debug`. It captures EVERYTHING, continuously, onto a FAT partition labelled
      # NIXRESCUE (the stick's own ESP, when the medium has one): the whole initrd journal, the
      # kernel log, the block/USB/Thunderbolt view, every unit, the resolver's files, every few
      # seconds from the first moment udev runs until switch-root, then the whole system journal
      # in stage 2. A hang anywhere still leaves the last snapshot; nothing has to be typed.
      boot.initrd.systemd.services.nixrescue-capture = {
        description = "nixrescue (debug): capture all logs onto the medium";
        unitConfig = { DefaultDependencies = false; ConditionKernelCommandLine = "nixrescue.debug"; };
        wantedBy = [ "initrd.target" ];
        after = [ "systemd-udevd.service" "systemd-modules-load.service" ];
        before = [ "initrd-switch-root.target" ];
        conflicts = [ "initrd-switch-root.target" ];
        serviceConfig = { Type = "simple"; };
        # No util-linux package in `path`: lsblk/blkid/mount/dmesg are the initrd's own (see the extraBin note above).
        path = [ pkgs.coreutils pkgs.gnugrep pkgs.usbutils ];
        script = ''
          snap() {
            echo "=== nixrescue debug capture $(date -u +%FT%TZ) uptime=$(cut -d' ' -f1 /proc/uptime)"
            echo "--- cmdline"; cat /proc/cmdline
            echo "--- block devices"; for ev in /sys/class/block/*/uevent; do d=$(dirname "$ev"); echo "$(basename "$d") size=$(cat "$d/size" 2>/dev/null) $(grep -E '^PARTNAME=' "$ev")"; done
            echo "--- lsblk"; lsblk -o NAME,SIZE,TRAN,MODEL,PARTLABEL,LABEL,FSTYPE 2>&1
            echo "--- usb"; lsusb 2>&1
            echo "--- thunderbolt"; for d in /sys/bus/thunderbolt/devices/*; do echo "$d authorized=$(cat "$d/authorized" 2>/dev/null)"; done
            echo "--- memory"; cat /proc/meminfo | head -5
            echo "--- mounts"; cat /proc/mounts
            echo "--- resolver log"; cat /run/nixrescue-resolve.log 2>&1
            echo "--- resolver rejections"; cat /run/nixrescue-slot-rejections 2>&1
            echo "--- resolver slot info"; cat /run/nixrescue-active-slot-info 2>&1
            echo "--- units"; /bin/systemctl list-units --all --no-pager 2>&1
            echo "--- failed units"; /bin/systemctl --failed --no-pager 2>&1
            echo "--- journal (all, this boot)"; /bin/journalctl -b -o short-monotonic --no-pager 2>&1
            echo "--- kernel log (all)"; dmesg 2>&1
          }
          boot_id=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null | cut -c1-8)
          mkdir -p /mnt-capture
          n=0
          while :; do
            n=$((n + 1))
            snap > /run/nixrescue-capture.txt 2>&1
            for ev in /sys/class/block/*/uevent; do
              dev=/dev/$(basename "$(dirname "$ev")")
              # The slot stick's ESP is NIXRESCUE; the live ISO's is EFIBOOT (nixpkgs
              # iso-image.nix). Either medium's own ESP is the writable place this capture may
              # use -- a CD has neither, and then the console/journal keeps the record.
              case "$(blkid -o value -s LABEL "$dev" 2>/dev/null)" in NIXRESCUE | EFIBOOT) ;; *) continue ;; esac
              if mount -t vfat -o rw "$dev" /mnt-capture 2>/dev/null; then
                mkdir -p /mnt-capture/rescue/debug
                cp /run/nixrescue-capture.txt "/mnt-capture/rescue/debug/initrd-$boot_id.txt"
                sync; umount /mnt-capture
              fi
            done
            [ "$n" -le 10 ] && sleep 2 || sleep 5
          done
        '';
      };
      systemd.services.nixrescue-capture = {
        description = "nixrescue (debug): capture the whole system journal onto the medium";
        unitConfig.ConditionKernelCommandLine = "nixrescue.debug";
        wantedBy = [ "multi-user.target" ];
        path = [ pkgs.coreutils pkgs.util-linux pkgs.systemd ];
        serviceConfig.Type = "simple";
        script = ''
          boot_id=$(cut -c1-8 /proc/sys/kernel/random/boot_id)
          m=$(mktemp -d)
          for i in $(seq 1 60); do
            dev=$(blkid -L NIXRESCUE 2>/dev/null || blkid -L EFIBOOT 2>/dev/null || true)
            if [ -n "$dev" ] && mount -t vfat -o rw "$dev" "$m" 2>/dev/null; then
              mkdir -p "$m/rescue/debug"
              { journalctl -b -o short-monotonic --no-pager; echo "--- failed"; systemctl --failed --no-pager; } > "$m/rescue/debug/system-$boot_id.txt" 2>&1
              sync; umount "$m"
            fi
            sleep 10
          done
        '';
      };
    }
    (lib.mkIf meshEnabled {
      # --- the overlay: the Yggdrasil-ng mesh node, started by nixrescue-mesh (from
      # nixrescue-unlock) once the vault has given the machine's own node key. No wantedBy:
      # without a key in the vault the unit stays down and the rescue is reachable on the LAN
      # only. Firewall: nothing is added for the mesh interface beyond the daemon's own
      # listener ports (the same ones the registry's listeners use, opened like a normal
      # configuration opens them); SSH works from the mesh exactly as from the LAN.
      boot.kernelModules = [ "tun" ];
      networking.firewall.allowedTCPPorts = meshListenPorts;
      systemd.services.yggdrasil-ng = {
        description = "Yggdrasil-ng mesh node of the rescue (the machine's own key, from the vault)";
        # not ordered after network-online: nixrescue-unlock waits for this start, and a
        # machine without a cable must not delay sshd and the login by the online timeout;
        # the daemon redials its peers by itself
        unitConfig.ConditionPathExists = "${stateDir}/mesh/node.toml";
        serviceConfig = {
          ExecStart = "${cfg.meshPackage}/bin/yggdrasil -c ${stateDir}/mesh/node.toml -l warn";
          RuntimeDirectory = "yggdrasil-ng";
          RuntimeDirectoryMode = "0700";
          Restart = "always";
          RestartSec = 2;
          AmbientCapabilities = [ "CAP_NET_ADMIN" ];
          CapabilityBoundingSet = [ "CAP_NET_ADMIN" ];
          DeviceAllow = [ "/dev/net/tun rw" ];
          NoNewPrivileges = true;
          PrivateTmp = true;
        };
      };
    })
  ];
}
