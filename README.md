# archiso

Reproducible CachyOS-based installation ISO for two machines. The profile is
chosen at install time, so one image installs either machine.

- **Desktop:** AMD Ryzen 9 9900X, CachyOS Zen4, x86-64-v4.
- **Laptop:** Intel Core i5-1135G7, CachyOS x86-64-v3.

The ISO installs a shared MangoWM environment onto a whole disk: GPT, a 1 GiB
FAT32 EFI System Partition mounted at `/boot`, one ext4 root partition using all
remaining space, zram for swap. There is no separate `/home` partition, no LUKS,
no Btrfs and no snapshots.

## Status

All milestones are complete.

| Milestone | Scope | Status |
| --- | --- | --- |
| 1 | Repository initialization | done |
| 2 | Package inventory | done |
| 3 | CachyOS repository integration | done |
| 4 | System configuration | done |
| 5 | Dotfiles and user environment | done |
| 6 | Secrets backup and restoration | done |
| 7 | Installer implementation | done |
| 8 | ISO generation | done |
| 9 | Validation | done |

The installer runs a small fzf/gum UI, ranks the Arch and CachyOS mirrors once
inside the live environment and copies the ranked lists to the target. DNS goes
through `dnscrypt-proxy` to Quad9 over DoH with Cloudflare as the fallback,
with site-level block rules; an
nftables host firewall and the Tailscale and openconnect/vpn-slice packages are
installed on both profiles. Helium is the default browser, with hardened
Chromium policies, local-DNS settings and web MIME handlers set at install.

## Layout

```text
common/     packages, dotfiles, system config, shared scripts
desktop/    desktop-only packages, pacman config, profile
laptop/     laptop-only packages, pacman config, profile
installer/  installation scripts
secrets/    encrypted secret backup tooling
iso/        Archiso profiles and build script
scripts/    repository maintenance scripts
output/     generated ISO artifacts (not tracked)
```

## Build

```bash
./iso/build.sh
```

Expected artifacts:

```text
output/arch-unified.iso
output/arch-unified.iso.sha256
```

## Safety

Selecting a disk erases its partition table and all data. The installer never
selects a disk automatically and requires explicit confirmation of the selected
device.

The interactive installer can set the `enes` and `root` passwords and can expire
the non-root password so it must be changed at first login. Without that, the
default password is the account name; change it after the first boot. The live
ISO randomizes its root password on every boot and prints it on the local
console.

Secrets are split into a portable `base` archive (GPG, gopass, gh) and a
host-specific `machine` archive (`~/.ssh`, Tailscale state). The installer can
pick both in one step, and refuses machine archives from another hostname.

DNS blocking lives in `common/system/etc/dnscrypt-proxy/blocked-names.txt`.
`common/blocked-hosts.txt` remains for exact `/etc/hosts` blocks and is empty by
default. Both are name-level only: browser DoH, a VPN, or direct IP access
bypasses them.

Never commit secrets or generated ISO files.

## License

MIT. See `LICENSE`.
