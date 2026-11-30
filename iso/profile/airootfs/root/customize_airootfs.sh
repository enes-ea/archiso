#!/usr/bin/env bash
# Runs inside the live image during the archiso build.
set -euo pipefail

systemctl enable NetworkManager.service
systemctl enable systemd-resolved.service
systemctl enable sshd.service
systemctl enable live-root-password.service
systemctl mask systemd-firstboot.service

# Live-only root access for remote installer use. The root password is
# randomized on every boot by live-root-password.service and printed on the
# local console. The target account setup is separate.
install -d /etc/ssh/sshd_config.d
printf 'PermitRootLogin yes\nPasswordAuthentication yes\n' \
	>/etc/ssh/sshd_config.d/10-root-login.conf
chmod 755 /usr/local/bin/live-root-password

# GPG in the live console needs a TTY pinentry and a known terminal.
install -d -m 700 /root/.gnupg
printf 'pinentry-program /usr/bin/pinentry-tty\n' >/root/.gnupg/gpg-agent.conf
cat >/etc/profile.d/gpg-tty.sh <<'EOF'
if [ -t 0 ]; then export GPG_TTY=$(tty); fi
EOF

# pacstrap uses the live mirrorlist, so keep Arch mirrors active here.
cat >/etc/pacman.d/mirrorlist <<'EOF'
Server = https://archlinux.cachyos.org/repo/$repo/os/$arch
Server = https://mirror.alastyr.com/archlinux/$repo/os/$arch
Server = https://mirror.verinomi.com/archlinux/$repo/os/$arch
Server = https://geo.mirror.pkgbuild.com/$repo/os/$arch
EOF

# Avoid systemd-firstboot prompting before the installer starts.
ln -sf /usr/share/zoneinfo/Europe/Istanbul /etc/localtime
printf 'LANG=en_US.UTF-8\n' >/etc/locale.conf
printf 'KEYMAP=us\n' >/etc/vconsole.conf

chmod 755 /opt/archiso/installer/*.sh
chmod 755 /opt/archiso/common/dotfiles/bin/*

cat >/etc/motd <<'EOF'

  Arch/CachyOS installer image

  Install the system:
    /opt/archiso/installer/install.sh

  The installer starts automatically on tty1. It asks for the profile and the
  target disk, ranks the Arch and CachyOS mirrors, then requires you to type the
  disk name before it erases anything.

  tty2 is a plain root shell if you need one.

  SSH is enabled for root. The password is random per boot and is shown on the
  local console (tty1/tty2). Reboot to generate a new one.

  Fish is installed but is not the login shell. Start it with: fish

EOF

ln -sfn /opt/archiso/installer/install.sh /root/install.sh
