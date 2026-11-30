# Secrets backup and restoration

Personal keys never enter Git or the ISO. They travel as encrypted archives on
a separate USB stick, normally the Ventoy device.

## Two archive kinds

| Kind | Contents | Use |
| --- | --- | --- |
| `base` | `~/.gnupg`, gopass store and config, `~/.config/gh` | portable, same on every machine |
| `machine` | whole `~/.ssh`, `/var/lib/tailscale/tailscaled.state` | this host only |

Restoring a machine archive on another machine would make both hosts claim the
same SSH setup and Tailscale node identity. The machine archive records the
source hostname and is refused when it does not match the target.

Every archive carries an encrypted `META` file with its kind and source
hostname. The kind controls what the restore is allowed to write: a base
archive can never write `.ssh` or Tailscale state, and a machine archive can
never write gpg, gopass or gh files.

## Create an archive

Run on the installed machine. The machine kind needs `sudo` to read the
Tailscale state.

```bash
sudo ./secrets/backup.sh base    /run/media/$USER/VENTOY/secrets-base.tar.gz.gpg
sudo ./secrets/backup.sh machine /run/media/$USER/VENTOY/secrets-laptop-machine.tar.gz.gpg
```

- Prompts for a passphrase. It is not stored anywhere. Use the same passphrase
  for both archives to keep restore prompts familiar.
- `tailscaled` is stopped for the state snapshot and restarted afterwards.
- Refuses to overwrite an existing file.
- Writes a `.sha256` next to the archive.
- Prints only the kind, source names, size and checksum. Never prints secrets.

The archive is a snapshot. After rotating GPG or SSH keys, or changing the
gopass store, run the backup again; the old archive still contains the old
keys. Delete or rename the previous archive first because `backup.sh` refuses
to overwrite.

## Restore during installation

The installer offers one picker for the secrets disk. Use Tab to select both
archives in the same step, then Enter:

- base is portable and recommended for both machines;
- machine is optional and host-specific.

Each archive is decrypted and restored in turn; machine failures or a hostname
mismatch are warnings, base failures abort the install.

Manual form, against the mounted target root:

```bash
./installer/restore-secrets.sh --root /mnt --user enes --kind auto \
  /run/media/$USER/VENTOY/secrets-base.tar.gz.gpg
```

- `--kind auto` reads `META`; `--kind base|machine` asserts the expected kind.
- Refuses to overwrite existing paths unless `--force` is given.
- Verifies the `.sha256` next to the archive when it exists.
- Decrypts into a private temporary directory that is removed on exit.
- Sets 700 on secret directories, 600 on SSH and gh files, restores the
  Tailscale state as `root:root` 700/600, and chowns home files to the target
  user.

Hostname mismatch exits with code 3; use `--force` only when you really mean to
move a node identity.

## Tailscale

The restored state keeps the node key, advertised routes and prefs, so
`tailscaled` comes back as the same tailnet node without `tailscale up`. The
service is enabled by the installer. Without a machine archive the node stays
logged out; run `tailscale up` with your usual flags after first boot.

## Test round trip

```bash
./secrets/test-roundtrip.sh
```

Uses disposable fake keys and a temporary Tailscale state. It never reads real
key material.

## Rules

- Never commit an archive, a passphrase, or a decrypted tree.
- Never print file contents during backup or restore.
- Test restoration with disposable credentials before trusting it.
- The system disk stays unencrypted. This archive is the only protection for
  the keys it carries, so the passphrase must be strong.
