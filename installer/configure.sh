#!/usr/bin/env bash
# Target system configuration inside the mounted root. Sourced by install.sh.

kernel_name() {
	local profile=$1 repo_root=$2
	local preset
	preset=$(find "$repo_root/$profile/profile/etc/mkinitcpio.d" -name '*.preset' -printf '%f\n' | head -1)
	[[ -n $preset ]] || die "no mkinitcpio preset for profile $profile"
	printf '%s' "${preset%.preset}"
}

copy_tree() {
	local source=$1 destination=$2
	[[ -d $source ]] || return 0
	run cp -a "$source/." "$destination/"
}

# sudo ignores drop-ins with unsafe ownership or permissions.
secure_sudoers_dropins() {
	local mountpoint=$1
	local dropin="$mountpoint/etc/sudoers.d/10-timestamp"

	if [[ $DRY_RUN -eq 1 ]]; then
		printf '[dry-run] set root:root 0440 on %s\n' "$dropin"
		return 0
	fi

	[[ -f $dropin ]] || die "sudoers drop-in missing: $dropin"
	chown root:root "$dropin"
	chmod 0440 "$dropin"
}

# The roadmap requires noatime on the root filesystem. genfstab writes the
# kernel defaults, so rewrite only the root ext4 options field.
set_root_noatime() {
	local fstab=$1

	sed -i -E \
		'/^[^#].*[[:space:]]\/[[:space:]]+ext4[[:space:]]+/ s#([[:space:]])rw,relatime(,|[[:space:]])#\1rw,noatime\2#' \
		"$fstab"
	grep -qE '^[^#].*[[:space:]]/[[:space:]]+ext4[[:space:]]+[^[:space:]]*noatime' "$fstab" ||
		die "failed to set noatime on the root filesystem in $fstab"
}

# /tmp is a fixed-size tmpfs so a runaway build cannot consume all RAM. The
# cap is profile-specific: 8G on the 32 GiB desktop, 4G on the 16 GiB laptop.
add_tmpfs_tmp() {
	local mountpoint=$1 profile=$2 repo_root=$3
	local spec="$repo_root/$profile/profile/fstab.tmpfs"

	[[ -f $spec ]] || return 0
	if [[ $DRY_RUN -eq 1 ]]; then
		printf '[dry-run] append %s to %s/etc/fstab\n' "$spec" "$mountpoint"
		return 0
	fi
	cat "$spec" >>"$mountpoint/etc/fstab"
}

# Append common/blocked-hosts.txt entries to the target /etc/hosts. This is a
# name-level block: it stops A/AAAA resolution for the domain, but not DoH or
# direct IP access. See the manifest comments for the caveats.
apply_blocked_hosts() {
	local mountpoint=$1 repo_root=$2
	local manifest="$repo_root/common/blocked-hosts.txt"
	[[ -f $manifest ]] || return 0

	local domain count=0
	while read -r domain _; do
		[[ -n $domain ]] || continue
		[[ $domain =~ ^[A-Za-z0-9._-]+$ ]] || {
			warn "skipping invalid blocked host: $domain"
			continue
		}
		count=$((count + 1))
		if [[ $DRY_RUN -eq 1 ]]; then
			printf '[dry-run] block %s in %s/etc/hosts\n' "$domain" "$mountpoint"
			continue
		fi
		[[ -f $mountpoint/etc/hosts ]] ||
			printf '127.0.0.1 localhost\n::1 localhost\n' >"$mountpoint/etc/hosts"
		grep -qxF "0.0.0.0 $domain" "$mountpoint/etc/hosts" ||
			printf '0.0.0.0 %s\n' "$domain" >>"$mountpoint/etc/hosts"
		grep -qxF ":: $domain" "$mountpoint/etc/hosts" ||
			printf ':: %s\n' "$domain" >>"$mountpoint/etc/hosts"
	done < <(awk '!/^[[:space:]]*#/ && NF { print $1 }' "$manifest")

	[[ $count -eq 0 ]] || log "blocked $count host(s) in /etc/hosts"
}

# Catch a target that kept the packaged example config instead of the managed
# one. That silently leaves dnscrypt-proxy without a pinned server, wildcard
# blocks or the local listener.
verify_managed_config() {
	local mountpoint=$1
	local conf=$mountpoint/etc/dnscrypt-proxy/dnscrypt-proxy.toml

	if [[ $DRY_RUN -eq 1 ]]; then
		printf '[dry-run] verify %s is the managed dnscrypt-proxy config\n' "$conf"
		return 0
	fi
	[[ -f $conf ]] || die "dnscrypt-proxy config was not copied to $conf"
	if grep -q 'This is an example configuration file' "$conf"; then
		die "dnscrypt-proxy still has the packaged example config: $conf"
	fi
	grep -q '^server_names' "$conf" ||
		die "dnscrypt-proxy has no pinned server in $conf"
	arch-chroot "$mountpoint" dnscrypt-proxy -check \
		-config /etc/dnscrypt-proxy/dnscrypt-proxy.toml ||
		die "dnscrypt-proxy rejected its configuration"
}

# Compile the system-wide dconf defaults so GTK4 and libadwaita applications
# start in dark mode before the user's own dconf database exists. GTK3 already
# honours gtk-application-prefer-dark-theme in the dotfiles settings.ini.
compile_dconf_defaults() {
	local mountpoint=$1

	if [[ $DRY_RUN -eq 1 ]]; then
		printf '[dry-run] dconf update in %s\n' "$mountpoint"
		return 0
	fi
	[[ -f $mountpoint/etc/dconf/profile/user ]] ||
		die "dconf profile missing: $mountpoint/etc/dconf/profile/user"
	[[ -f $mountpoint/etc/dconf/db/local.d/00-dark-mode ]] ||
		die "dconf dark-mode default missing"
	run arch-chroot "$mountpoint" dconf update ||
		die "dconf update failed"
	[[ -s $mountpoint/etc/dconf/db/local ]] ||
		die "dconf system database was not generated"
}

apply_configuration() {
	local mountpoint=$1 profile=$2 repo_root=$3 disk=$4

	log "copying shared system configuration"
	copy_tree "$repo_root/common/system/etc" "$mountpoint/etc"
	copy_tree "$repo_root/$profile/profile/etc" "$mountpoint/etc"
	copy_tree "$repo_root/$profile/system/etc" "$mountpoint/etc"
	compile_dconf_defaults "$mountpoint"
	verify_managed_config "$mountpoint"
	secure_sudoers_dropins "$mountpoint"

	local root_uuid
	if [[ $DRY_RUN -eq 1 ]]; then
		root_uuid=dry-run-uuid
	else
		root_uuid=$(blkid -s UUID -o value "$(partition_path "$disk" 2)") || true
		[[ -n ${root_uuid:-} ]] || die "cannot read root partition UUID"
	fi

	log "writing kernel command line"
	if [[ $DRY_RUN -eq 1 ]]; then
		printf '[dry-run] sed -i s/@ROOT_UUID@/%s/ %s/etc/kernel/cmdline\n' "$root_uuid" "$mountpoint"
	else
		sed -i "s/@ROOT_UUID@/$root_uuid/" "$mountpoint/etc/kernel/cmdline"
	fi

	log "generating locale"
	if [[ $DRY_RUN -eq 1 ]]; then
		printf '[dry-run] enable en_US.UTF-8 in %s/etc/locale.gen\n' "$mountpoint"
	else
		sed -i 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' "$mountpoint/etc/locale.gen"
	fi
	run arch-chroot "$mountpoint" locale-gen

	log "setting hardware clock"
	run arch-chroot "$mountpoint" hwclock --systohc

	log "generating fstab"
	if [[ $DRY_RUN -eq 1 ]]; then
		printf '[dry-run] genfstab -U %s >> %s/etc/fstab\n' "$mountpoint" "$mountpoint"
		printf '[dry-run] set noatime on the root ext4 in %s/etc/fstab\n' "$mountpoint"
		add_tmpfs_tmp "$mountpoint" "$profile" "$repo_root"
	else
		genfstab -U "$mountpoint" >>"$mountpoint/etc/fstab"
		set_root_noatime "$mountpoint/etc/fstab"
		add_tmpfs_tmp "$mountpoint" "$profile" "$repo_root"
	fi

	apply_blocked_hosts "$mountpoint" "$repo_root"
}

create_user() {
	local mountpoint=$1 user=$2 groups=$3 shell=$4
	local password

	if [[ $user == root ]]; then
		password=${INSTALL_ROOT_PASSWORD:-${INSTALL_PASSWORD:-root}}
	else
		password=${INSTALL_PASSWORD:-$user}
	fi

	if [[ $user == root ]]; then
		log "configuring root account"
	else
		log "creating user $user"
		# Use the live shadow tools against the target root instead of
		# arch-chroot, so a missing /usr/bin/useradd in the target cannot
		# produce a bare chroot error.
		run useradd --root "$mountpoint" --create-home \
			--groups "$groups" --shell "$shell" "$user"
	fi

	if [[ $DRY_RUN -eq 1 ]]; then
		printf '[dry-run] set password for %s\n' "$user"
	else
		printf '%s:%s\n' "$user" "$password" | chpasswd --root "$mountpoint"
	fi
}

# Packages that ship sysusers.d entries (libvirt, qemu, ...) only materialize
# those groups at first boot. create_users needs them now, so create any group
# declared in users.txt that is still missing. This avoids depending on
# systemd-sysusers being present in the target at install time.
ensure_declared_groups() {
	local mountpoint=$1 repo_root=$2
	local manifest="$repo_root/common/users.txt"
	local user groups group

	[[ -f $manifest ]] || die "user manifest not found: $manifest"
	while IFS=: read -r user groups _; do
		[[ -n $user ]] || continue
		IFS=, read -r -a list <<<"${groups:-wheel}"
		for group in "${list[@]}"; do
			[[ -n $group ]] || continue
			if awk -F: -v g="$group" '$1 == g { found = 1 } END { exit !found }' \
				"$mountpoint/etc/group" 2>/dev/null; then
				continue
			fi
			log "creating missing group $group"
			run groupadd --root "$mountpoint" --system "$group"
		done
	done < <(awk '!/^[[:space:]]*#/ && NF' "$manifest")
}

create_users() {
	local mountpoint=$1 repo_root=$2
	local manifest="$repo_root/common/users.txt"
	[[ -f $manifest ]] || die "user manifest not found: $manifest"

	local user groups shell
	while IFS=: read -r user groups shell; do
		[[ -n $user ]] || continue
		create_user "$mountpoint" "$user" "${groups:-wheel}" "${shell:-/bin/bash}"
		if [[ $user != root && ${FORCE_PASSWORD_CHANGE:-0} -eq 1 ]]; then
			log "expiring password for $user"
			run chage --root "$mountpoint" -d 0 "$user"
		fi
	done < <(awk '!/^[[:space:]]*#/ && NF' "$manifest")

	log "allowing wheel group sudo"
	if [[ $DRY_RUN -eq 1 ]]; then
		printf '[dry-run] enable wheel sudo in %s/etc/sudoers\n' "$mountpoint"
	else
		sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' "$mountpoint/etc/sudoers"
	fi
	run arch-chroot "$mountpoint" visudo --check
}

# Create the target user's home layout from common/home-dirs.txt. The same
# manifest feeds ~/.config/user-dirs.dirs so tools resolve the XDG paths to
# the directories that actually exist.
create_home_dirs() {
	local mountpoint=$1 repo_root=$2 user=$3
	local manifest="$repo_root/common/home-dirs.txt"
	[[ -f $manifest ]] || die "home directory manifest not found: $manifest"

	local home="/home/$user"
	local dir xdg ids uid gid

	if [[ $DRY_RUN -eq 1 ]]; then
		uid=0 gid=0
	else
		ids=$(target_ids "$mountpoint" "$user")
		IFS=: read -r uid gid <<<"$ids"
	fi

	log "creating home directories for $user"
	while read -r dir xdg; do
		[[ -n $dir ]] || continue
		run install -d -o "$uid" -g "$gid" -m 755 "$mountpoint$home/$dir"
		# install -d only applies the owner to the final component, so the
		# intermediate directories stay root-owned. Fix the top level.
		run chown -R "$uid:$gid" "$mountpoint$home/${dir%%/*}"
	done < <(awk '!/^[[:space:]]*#/ && NF { print $1, $2 }' "$manifest")

	if [[ $DRY_RUN -eq 1 ]]; then
		printf '[dry-run] write %s%s/.config/user-dirs.dirs\n' "$mountpoint" "$home"
		printf '[dry-run] write %s%s/.config/user-dirs.conf\n' "$mountpoint" "$home"
		return 0
	fi

	run install -d -o "$uid" -g "$gid" -m 755 "$mountpoint$home/.config"
	{
		printf '# Generated by installer/configure.sh from common/home-dirs.txt.\n'
		while read -r dir xdg; do
			[[ -n $dir && -n $xdg ]] || continue
			# shellcheck disable=SC2016 # $HOME must stay literal for the target user.
			printf 'XDG_%s_DIR="$HOME/%s"\n' "$xdg" "$dir"
		done < <(awk '!/^[[:space:]]*#/ && NF { print $1, $2 }' "$manifest")
	} >"$mountpoint$home/.config/user-dirs.dirs"
	chown "$uid:$gid" "$mountpoint$home/.config/user-dirs.dirs"
	chmod 644 "$mountpoint$home/.config/user-dirs.dirs"

	printf 'enabled=False\n' >"$mountpoint$home/.config/user-dirs.conf"
	chown "$uid:$gid" "$mountpoint$home/.config/user-dirs.conf"
	chmod 644 "$mountpoint$home/.config/user-dirs.conf"
}

# Go reads ~/.config/go/env for every invocation, so this keeps the module
# cache inside XDG paths even when a process starts without the shell rc files.
configure_go_env() {
	local mountpoint=$1 user=$2

	if [[ $DRY_RUN -eq 1 ]]; then
		printf '[dry-run] go env -w GOPATH=/home/%s/.local/share/go (as %s)\n' "$user" "$user"
		return 0
	fi

	run arch-chroot "$mountpoint" runuser -u "$user" -- \
		env HOME="/home/$user" go env -w GOPATH="/home/$user/.local/share/go"
}

# Nightly is required by the Neovim Rust tooling. Keep rustup and cargo state
# inside XDG paths so no ~/.rustup or ~/.cargo lands in $HOME.
configure_rust_toolchains() {
	local mountpoint=$1 user=$2
	local -a rustup_env=(
		env
		"HOME=/home/$user"
		"RUSTUP_HOME=/home/$user/.local/share/rustup"
		"CARGO_HOME=/home/$user/.local/share/cargo"
	)

	if [[ $DRY_RUN -eq 1 ]]; then
		printf '[dry-run] rustup toolchains stable (default) and nightly (as %s)\n' \
			"$user"
		return 0
	fi

	# Stable is what builds packages and what paru-git needs during install.
	run arch-chroot "$mountpoint" runuser -u "$user" -- \
		"${rustup_env[@]}" rustup toolchain install stable \
		--profile minimal --no-self-update
	run arch-chroot "$mountpoint" runuser -u "$user" -- \
		"${rustup_env[@]}" rustup default stable

	# Nightly stays installed for the Neovim tooling, but not as the default.
	run arch-chroot "$mountpoint" runuser -u "$user" -- \
		"${rustup_env[@]}" rustup toolchain install nightly \
		--profile minimal --no-self-update
}

# Point the web handlers at Helium for the target user. The system-wide
# /etc/xdg/mimeapps.list covers the same defaults; this also updates the
# user's mimeapps.list through xdg-utils.
configure_browser_defaults() {
	local mountpoint=$1 user=$2
	local home="/home/$user"

	if [[ $DRY_RUN -eq 1 ]]; then
		printf '[dry-run] set Helium as the default browser for %s\n' "$user"
		return 0
	fi

	log "setting Helium as the default browser for $user"
	run arch-chroot "$mountpoint" runuser -u "$user" -- \
		env HOME="$home" xdg-mime default helium.desktop \
		x-scheme-handler/http x-scheme-handler/https text/html application/xhtml+xml ||
		warn "could not set the default MIME handlers with xdg-mime"
	run arch-chroot "$mountpoint" runuser -u "$user" -- \
		env HOME="$home" xdg-settings set default-web-browser helium.desktop ||
		warn "could not set the default browser with xdg-settings; /etc/xdg/mimeapps.list still applies"
}

enable_services() {
	local mountpoint=$1 profile=$2 repo_root=$3

	local -a units=()
	mapfile -t units < <(
		{
			read_manifest "$repo_root/common/system/services.txt"
			read_manifest "$repo_root/$profile/profile/services.txt"
		} | awk '!seen[$0]++'
	)

	local unit check
	for unit in "${units[@]}"; do
		# systemctl list-unit-files never matches a template instance such as
		# syncthing@enes.service. Check the template, enable the instance.
		check=$unit
		if [[ $unit == *@*.* ]]; then
			check="${unit%@*}@.service"
		fi
		if [[ $DRY_RUN -eq 1 ]] || arch-chroot "$mountpoint" systemctl list-unit-files "$check" >/dev/null 2>&1; then
			run arch-chroot "$mountpoint" systemctl enable "$unit"
		else
			warn "unit not installed, skipping: $unit"
		fi
	done
}

build_uki() {
	local mountpoint=$1

	log "building unified kernel image"
	run arch-chroot "$mountpoint" mkinitcpio --allpresets
}

create_boot_entry() {
	local mountpoint=$1 profile=$2 repo_root=$3 disk=$4
	local preset uki_path loader

	preset=$(find "$repo_root/$profile/profile/etc/mkinitcpio.d" -name '*.preset' | head -1)
	[[ -n $preset ]] || die "no mkinitcpio preset for profile $profile"

	uki_path=$(awk -F'"' '/^default_uki=/ { print $2; exit }' "$preset")
	[[ -n $uki_path ]] || die "no default_uki in $preset"

	if [[ $DRY_RUN -eq 0 && ! -f "$mountpoint$uki_path" ]]; then
		die "unified kernel image not found: $uki_path"
	fi

	loader="\\"
	loader+=$(printf '%s' "${uki_path#/boot/}" | sed 's|/|\\|g')

	log "creating UEFI boot entry"
	run efibootmgr --create --disk "$disk" --part 1 --label 'Arch Linux' --loader "$loader"
}
