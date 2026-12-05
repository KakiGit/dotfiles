## Install

`bash -c "$(curl -fsSL https://raw.githubusercontent.com/KakiGit/dotfiles/refs/heads/master/setup.sh)"`

## New Arch system provisioning

Run this inside `arch-chroot` after partitioning, `pacstrap`, and `genfstab`:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/KakiGit/dotfiles/master/arch-linux-install.sh)
```

The first run creates the installer workspace and exits:

```text
/root/arch-install/identity.yml
/root/arch-install/credentials.env
/root/arch-install/wifi.env
/root/arch-install/ssh_keys.txt
```

Fill them, plug in an enrolled YubiKey, then run the same command again. The
second run installs the core UX (NetworkManager + iwd, PipeWire, ly + sway,
Waybar, Wofi, Ghostty, fish, tmux, nvim, fcitx5), configures GRUB/initramfs, applies
the dotfiles, and registers the host. If the YubiKey is missing or not
enrolled, it exits before reboot so you can replug and rerun.

`wifi.env` must be exactly two lines:

```text
SSID=...
PASSWORD=...
```

If it is missing or malformed, the installer prompts. Secrets stay in
`/root/arch-install`, are mode `0600`, and are shredded after successful use.
`identity.yml` and the template examples are not secrets; the real
`identity.yml`, `credentials.env`, and `wifi.env` are gitignored.

Useful modes:

```bash
# only retry host registration (YubiKey plugged, interactive TTY needed)
bash <(curl -fsSL .../arch-linux-install.sh) --enroll-only

# install the version-controlled optional package list after first boot
bash <(curl -fsSL .../arch-linux-install.sh) --post-install
```

Optional apps live in `ansible/vars/packages_optional.yml`:

```yaml
optional_pacman: []
optional_aur: []
```

The installer also supports a local/scp checkout; if `ansible/` is next to
`arch-linux-install.sh`, it runs without downloading.

## Host-specific and encrypted config

The repo is generic and public. Per-machine settings live in `hosts/<id>/`, where
`<id>` is an opaque id derived as `base32(HMAC-SHA256(salt, hostname))[:16]`, and
every host file is sops-encrypted. Hostnames and contents are therefore never
exposed in this repository.

`setup.sh` decrypts the matching host directory into `~/.config/...`, which the
generic configs include (`config.d/` for sway/waybar/i3/hypr, `conf.d/` for
fish, `source`/`config-file` for zsh/tmux/ghostty). Only apps selected via
`FEATURES` are decrypted and applied.

### Commands

- `setup.sh host-id` — print this machine's derived id
- `setup.sh host-overlay` — (re)apply this machine's decrypted config for the apps in `FEATURES`
- `setup.sh register-host` — register this machine using an enrolled YubiKey, or the admin key placed at `~/.config/sops/age/admin-keys.txt` (the key is removed afterwards)
- `setup.sh scaffold <app/path>` — create a host file from a `.example` template
- `sops-edit.sh <app/path>` — edit a host file in `$EDITOR`; re-encrypts it and redeploys to `~/.config/`
- `setup.sh bootstrap-identity` — generate this machine's age key
- `setup.sh add-host <hostname> <age-pubkey>` — register a machine (admin)
- `setup.sh revoke-key <age_pub>` — remove an admin recipient and re-key every encrypted file (admin)
- `setup.sh rekey-host [hostname]` — re-key an existing host to this machine's key after a reinstall (admin)
- `setup.sh gen-sops-config` — regenerate `.sops.yaml` (admin)
- `setup.sh enroll-yubikey [admin-identity] [serial]` — enroll a YubiKey as an admin identity (admin)
- `setup.sh secure-admin-key [outfile]` — encrypt the admin key for offline storage

### Adding a machine

1. On the new machine run `setup.sh bootstrap-identity`, then send its public key.
2. On a machine with the admin identity run `setup.sh add-host <hostname> <age-pubkey>`.
3. On the new machine run `git pull && setup.sh`.

Or, on the new machine alone, using the admin identity:

1. Plug in an enrolled YubiKey and make sure `~/.config/sops/age/admin-identity.txt`
   exists (regenerate it from the plugged key if needed), or place the admin key
   at `~/.config/sops/age/admin-keys.txt`.
2. Run `setup.sh` (or `setup.sh register-host`). It generates this machine's
   key, registers itself against the salt/index, and shreds the admin key
   when one was used. If no identity is available, `setup.sh` prints these
   instructions instead.
3. Commit and push the registration (`git -C ~/dotfiles add -A && git commit
   && git push`) so other machines can encrypt to this one.

### Reinstalling a host

If a machine is reinstalled but keeps its hostname, its old age key is gone and
it can no longer decrypt its own files. On the reinstalled machine, plug in an
enrolled YubiKey, regenerate the local identity if needed (see above), and run:

```
setup.sh rekey-host
```

It generates a new host key if needed, rewrites `hosts/<id>/pubkey`, and
re-keys the host's existing files to the new key. The YubiKey (or a placed
admin key) is used only to decrypt the old files; the host keeps using its own
`keys.txt` afterwards. Commit and push the result.

### Secrets and keys

Never commit plaintext. Keep the admin private key offline
(`setup.sh secure-admin-key`), store its passphrase separately, and back the
encrypted blob up offsite. Each machine holds only its own key at
`~/.config/sops/age/keys.txt`; only that host and the admin key can read its
directory.

### YubiKey-backed admin key

The admin identity can live inside a YubiKey via
[`age-plugin-yubikey`](https://github.com/str4d/age-plugin-yubikey) (PIV,
firmware >= 5.2.3, `pcscd` running, sops >= 3.10). Enroll each key with cached
touch, passing the current admin identity if it is not at the default path and
optionally the new key's serial:

```
setup.sh enroll-yubikey [admin-identity] [serial]
```

The recipient is appended to `admin.pub` and every encrypted file is re-keyed to
include the YubiKey. The plugin identity is kept out of the repo at
`~/.config/sops/age/admin-identity.txt` (it holds no secret, but reveals the
YubiKey serial and slot). Regenerate it on any admin machine with the enrolled
key plugged in:

```
age-plugin-yubikey --identity > ~/.config/sops/age/admin-identity.txt
```

The old admin key stays valid as the recovery key. Admin commands (`add-host`,
`register-host`) pick up the local identity automatically. A host enrolling
itself only needs the YubiKey plugged in during `register-host`; afterwards it
uses its own `keys.txt` and the key can be unplugged.

To retire a key, first make a surviving admin identity available (regenerate
`admin-identity.txt` from that key and verify it decrypts `index.sops.json`),
then revoke the recipient:

```
setup.sh revoke-key <age_pub>
```

This removes the recipient and re-keys every encrypted file. Do not reset the
YubiKey until the command passes; commit `admin.pub`, `.sops.yaml`, and the
re-keyed files afterwards.

### Sandboxes

The sandbox containers run `setup.sh` too, but their hostname is random and
must not become a new host id. The sandbox pins a stable identity
(`DOTFILES_HOST=sandbox`, `hostname: sandbox`) and, because it is detected via
`SANDBOX_IN_CONTAINER`, applies only the generic config — the encrypted host
overlay and secrets are skipped. Set `DOTFILES_HOST_OVERLAY=1` to opt in.

## SMB mounts

`smb/smb.sh` converts a declarative mount list into systemd automount units:
shares appear on first access and unmount after 10 idle minutes. Mount points
belong outside `$HOME` (e.g. `/mnt/nas/media`), so login-time home scans never
trigger them; units also carry `nofail`, `soft` and a 30s mount timeout so an
unreachable NAS cannot stall boot. NAS address and account names live in the
encrypted host overlay (`hosts/<id>/smb/mounts.conf.sops`). Credentials are
never committed: create them locally with `smb.sh secret`, which writes
`/root/.config/smb/secrets/<account>` as `root:root` mode `0600`.

```
FEATURES=vim,fish,starship,fzf,smb setup.sh
setup.sh scaffold smb/mounts.conf && sops-edit.sh smb/mounts.conf
~/dotfiles/smb/smb.sh secret media   # prompt for username/password; root-only
~/dotfiles/smb/smb.sh dry            # preview the generated units
~/dotfiles/smb/smb.sh                # install via sudo (safe to re-run)
```

Server and firewall hardening steps: `smb/hardening-checklist.md`.

