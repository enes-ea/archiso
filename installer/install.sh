#!/usr/bin/env bash
# Installer entry point. Runs from the live ISO as root.
#
# Destructive: writes a new GPT partition table and formats two partitions on
# the disk you select. Every destructive step requires typed confirmation.
#
# Usage: install.sh [--profile desktop|laptop] [--disk /dev/X] [--user NAME]
#                    [--no-rank] [--dry-run]
set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd)
readonly SCRIPT_DIR
REPO_ROOT=$(dirname -- "$SCRIPT_DIR")
readonly REPO_ROOT
readonly MOUNTPOINT=/mnt
UI_LOG=${UI_LOG:-/tmp/archiso-install-ui.log}
INSTALL_LOG=${INSTALL_LOG:-/root/archiso-install.log}

# shellcheck source=installer/common.sh
. "$SCRIPT_DIR/common.sh"
# shellcheck source=installer/tui.sh
. "$SCRIPT_DIR/tui.sh"
# shellcheck source=installer/partition.sh
. "$SCRIPT_DIR/partition.sh"
# shellcheck source=installer/packages.sh
. "$SCRIPT_DIR/packages.sh"
# shellcheck source=installer/configure.sh
. "$SCRIPT_DIR/configure.sh"
# shellcheck source=installer/local-packages.sh
. "$SCRIPT_DIR/local-packages.sh"
# shellcheck source=installer/dotfiles.sh
. "$SCRIPT_DIR/dotfiles.sh"

PROFILE=
DISK=
TARGET_USER=enes
NO_RANK=0
INSTALL_ROOT_PASSWORD=
FORCE_PASSWORD_CHANGE=0

# Mount point used while a secrets archive is read from a removable disk. It is
# unmounted on exit so a failed restore does not leave the USB mounted.
ARCHIVE_MOUNT=

cleanup_archive_mount() {
	[[ -n $ARCHIVE_MOUNT ]] || return 0
	if mountpoint -q "$ARCHIVE_MOUNT"; then
		umount "$ARCHIVE_MOUNT" 2>/dev/null || umount -l "$ARCHIVE_MOUNT" 2>/dev/null || true
	fi
	rmdir -- "$ARCHIVE_MOUNT" 2>/dev/null || true
	ARCHIVE_MOUNT=
}

# A failed install must not leave the target root mounted.
cleanup_target_mount() {
	mountpoint -q "$MOUNTPOINT" || return 0
	umount -R "$MOUNTPOINT" 2>/dev/null || umount -Rl "$MOUNTPOINT" 2>/dev/null || true
}

cleanup_all() {
	cleanup_archive_mount
	# Never leave the temporary NOPASSWD drop-in behind.
	if mountpoint -q "$MOUNTPOINT"; then
		rm -f -- "$MOUNTPOINT/etc/sudoers.d/20-installer" 2>/dev/null || true
	fi
	cleanup_target_mount
}
trap cleanup_all EXIT

# AUR builds run as the target user and paru/makepkg install repo dependencies
# through sudo. The interactive prompt cannot work while output is captured by
# the spinner, so grant NOPASSWD for the target user during the install only.
enable_installer_sudo() {
	local mountpoint=$1

	if [[ $DRY_RUN -eq 1 ]]; then
		printf '[dry-run] grant temporary NOPASSWD sudo to %s\n' "$TARGET_USER"
		return 0
	fi
	run install -d -m 755 "$mountpoint/etc/sudoers.d"
	printf '%s ALL=(ALL) NOPASSWD: ALL\n' "$TARGET_USER" \
		>"$mountpoint/etc/sudoers.d/20-installer"
	chown root:root "$mountpoint/etc/sudoers.d/20-installer"
	chmod 0440 "$mountpoint/etc/sudoers.d/20-installer"
	arch-chroot "$mountpoint" visudo --check
}

disable_installer_sudo() {
	local mountpoint=$1

	[[ $DRY_RUN -eq 0 ]] || return 0
	rm -f -- "$mountpoint/etc/sudoers.d/20-installer"
}

usage() {
	cat >&2 <<'EOF'
Usage: install.sh [--profile desktop|laptop] [--disk /dev/X] [--user NAME]
                  [--no-rank] [--dry-run]

  --profile    Target profile. Prompted when omitted.
  --disk       Whole disk to erase. Prompted when omitted.
  --user       Account to populate with dotfiles and AUR packages. Default: enes
  --no-rank    Skip ranking the Arch and CachyOS mirror lists.
  --force-password-change
               Expire the non-root account passwords so the first login must
               change them.
  --dry-run    Print destructive commands instead of running them.

Accounts are predefined in common/users.txt. The default password is the
account name. The interactive installer can set a password and can expire it
instead. Change the default after the first boot.
EOF
}

while [[ $# -gt 0 ]]; do
	case $1 in
	--profile)
		PROFILE=${2:-}
		shift 2
		;;
	--disk)
		DISK=${2:-}
		shift 2
		;;
	--user)
		TARGET_USER=${2:-}
		shift 2
		;;
	--no-rank)
		NO_RANK=1
		shift
		;;
	--force-password-change)
		FORCE_PASSWORD_CHANGE=1
		shift
		;;
	--dry-run)
		DRY_RUN=1
		shift
		;;
	-h | --help)
		usage
		exit 0
		;;
	*)
		usage
		exit 64
		;;
	esac
done

detect_profile() {
	case $(awk -F': ' '/^vendor_id/ { print $2; exit }' /proc/cpuinfo) in
	AuthenticAMD) printf 'desktop' ;;
	GenuineIntel) printf 'laptop' ;;
	*) printf 'desktop' ;;
	esac
}

profile_items() {
	local detected=$1
	local desktop laptop

	desktop=$(printf 'desktop\tdesktop  |  AMD Ryzen 9 9900X  |  x86-64-v4 (Zen4)')
	laptop=$(printf 'laptop\tlaptop   |  Intel Core i5-1135G7  |  x86-64-v3')

	if [[ $detected == laptop ]]; then
		printf '%s\n%s\n' "$laptop" "$desktop"
	else
		printf '%s\n%s\n' "$desktop" "$laptop"
	fi
}

select_profile() {
	if [[ -n $PROFILE ]]; then
		[[ $PROFILE == desktop || $PROFILE == laptop ]] || die "invalid profile: $PROFILE"
		return
	fi

	if ! tui_available; then
		local answer
		printf 'Profile [desktop/laptop]: ' >&2
		read -r answer
		[[ $answer == desktop || $answer == laptop ]] || die "invalid profile: $answer"
		PROFILE=$answer
		return
	fi

	local detected answer
	local -a items=()
	detected=$(detect_profile)
	mapfile -t items < <(profile_items "$detected")
	answer=$(ui_menu "Select the target profile. The first entry matches this CPU." "" "${items[@]}") ||
		die "no profile selected"
	PROFILE=$answer
}

prompt_passwords() {
	if [[ -n ${INSTALL_PASSWORD:-} ]]; then
		log "using INSTALL_PASSWORD from the environment"
		return 0
	fi
	if ! tui_available; then
		return 0
	fi

	ui_phase "Account passwords"
	local first second
	if ui_confirm "Set a password for enes and root? Default is each account name."; then
		while true; do
			if ! first=$(ui_password "New password:"); then
				warn "cancelled; keeping the default account names"
				break
			fi
			if [[ -z $first ]]; then
				warn "empty password; keeping the default account names"
				break
			fi
			if ! second=$(ui_password "Repeat password:"); then
				warn "cancelled; keeping the default account names"
				break
			fi
			if [[ $first == "$second" ]]; then
				[[ ${#first} -ge 8 ]] || warn "password is shorter than 8 characters"
				INSTALL_PASSWORD=$first
				INSTALL_ROOT_PASSWORD=$first
				break
			fi
			warn "passwords do not match; try again"
			done
	fi

	if [[ $FORCE_PASSWORD_CHANGE -eq 0 ]] &&
		ui_confirm "Require a password change at the first login?"; then
		FORCE_PASSWORD_CHANGE=1
	fi
}

show_disks() {
	printf '\nAvailable disks:\n' >&2
	lsblk --paths --discard --nodeps --output NAME,SIZE,MODEL,SERIAL,TYPE >&2
	printf '\n' >&2
}

disk_items() {
	pacman -Q jq >/dev/null 2>&1 || return 1
	lsblk --json --paths --discard --nodeps --output NAME,SIZE,MODEL,SERIAL,TYPE |
		jq -r '.blockdevices[] |
			select(.type == "disk") |
			select(.name | test("/dev/(zram|loop|ram)") | not) |
			[.name, .size, (.model // "unknown"), (.serial // "none")] | @tsv'
}

# shellcheck disable=SC2016 # fzf expands {1} itself; keep it literal here.
DISK_PREVIEW='
printf "Layout of the selected disk:\n\n";
lsblk --paths --discard --output NAME,SIZE,FSTYPE,MOUNTPOINTS,LABEL {1};
printf "\nAll data on this disk is erased after the typed confirmation.\n";
if [ -n "$(lsblk -rno MOUNTPOINTS {1} | tr -d " ")" ]; then
	printf "WARNING: a partition is currently mounted.\n";
fi;
if findmnt -rno SOURCE / 2>/dev/null | grep -q "^$(printf %s {1})"; then
	printf "WARNING: this is the disk hosting the live system.\n";
fi
'

select_disk() {
	if [[ -n $DISK ]]; then
		return
	fi

	if ! tui_available; then
		show_disks
		local answer
		printf 'Target disk (exact path, e.g. /dev/nvme0n1): ' >&2
		read -r answer
		[[ -n $answer ]] || die "no disk selected"
		DISK=$answer
		return
	fi

	local -a items=()
	mapfile -t items < <(disk_items 2>/dev/null)
	[[ ${#items[@]} -gt 0 ]] || die "no disks found"

	local answer
	answer=$(ui_menu "Select the whole disk to erase. All partitions and data are lost." \
		"$DISK_PREVIEW" "${items[@]}") || die "no disk selected"
	DISK=$answer
}

check_network() {
	if curl --silent --fail --max-time 10 --head https://archlinux.org >/dev/null 2>&1; then
		return
	fi
	return 1
}

wifi_items() {
	command -v nmcli >/dev/null 2>&1 || return 1
	# Multiline output avoids ambiguity when an SSID contains a colon.
	nmcli -m multiline -f SSID,SIGNAL,SECURITY device wifi list 2>/dev/null |
		awk '
			function emit() {
				if (ssid != "") printf "%s\t%s  %s%%  %s\n", ssid, ssid, sig, sec
			}
			/^SSID:[[:space:]]*/ {
				emit(); ssid = $0; sub(/^SSID:[[:space:]]*/, "", ssid)
				sig = "?"; sec = "open"
			}
			/^SIGNAL:[[:space:]]*/ {
				sig = $0; sub(/^SIGNAL:[[:space:]]*/, "", sig)
				if (sig == "") sig = "?"
			}
			/^SECURITY:[[:space:]]*/ {
				sec = $0; sub(/^SECURITY:[[:space:]]*/, "", sec)
				if (sec == "") sec = "open"
			}
			END { emit() }
		' |
		awk -F'\t' '!seen[$1]++'
}

wifi_scan() {
	local i

	nmcli radio wifi on 2>/dev/null || true
	nmcli device wifi rescan 2>/dev/null || true
	for i in {1..15}; do
		if [[ -n $(wifi_items) ]]; then
			return 0
		fi
		sleep 1
	done
	return 1
}

connect_wifi() {
	local -a items=()
	local -a args
	local ssid password i hidden=0

	if ! nmcli -t -f DEVICE,TYPE device status 2>/dev/null | grep -q ':wifi$'; then
		warn "no Wi-Fi device found; use Ethernet or the nmtui entry"
	fi
	wifi_scan || warn "no Wi-Fi networks found yet; starting anyway"
	mapfile -t items < <(wifi_items)
	items+=($'__manual__\tEnter a hidden SSID manually')
	items+=($'__nmtui__\tOpen NetworkManager TUI (nmtui)')
	[[ ${#items[@]} -gt 0 ]] || return 1

	ssid=$(ui_menu "Select a Wi-Fi network" "" "${items[@]}") || return 1
	if [[ $ssid == __nmtui__ ]]; then
		if command -v nmtui-connect >/dev/null 2>&1; then
			nmtui-connect
		else
			nmtui
		fi
		return 1
	fi
	if [[ $ssid == __manual__ ]]; then
		ssid=$(ui_input "Wi-Fi SSID:" "") || return 1
		hidden=1
	fi
	[[ -n $ssid ]] || return 1

	password=$(ui_password "Wi-Fi password for $ssid (empty for open):") || true
	args=(nmcli device wifi connect "$ssid")
	[[ $hidden -eq 1 ]] && args+=(hidden yes)
	[[ -n $password ]] && args+=(password "$password")

	if ! ui_spin "connecting to $ssid" "${args[@]}"; then
		return 1
	fi

	for i in {1..20}; do
		check_network && return 0
		sleep 1
	done
	return 1
}

# Network is required before partitioning: otherwise the disk is wiped and
# pacstrap has nothing to install from.
ensure_network() {
	local i

	if check_network; then
		return 0
	fi
	warn "no internet connection detected"
	if [[ $DRY_RUN -eq 1 ]]; then
		warn "dry run: continuing without connectivity"
		return 0
	fi
	if ! tui_available || ! command -v nmcli >/dev/null 2>&1; then
		warn "connect with nmtui or nmcli, then rerun the installer"
		die "internet connection required"
	fi

	systemctl start NetworkManager 2>/dev/null || true
	for i in {1..10}; do
		nmcli general status >/dev/null 2>&1 && break
		sleep 1
	done
	rfkill unblock wifi 2>/dev/null || true
	nmcli radio wifi on 2>/dev/null || true
	while ! check_network; do
		if ! ui_confirm_yes "Connect to a Wi-Fi network now?"; then
			die "internet connection required for package installation"
		fi
		if connect_wifi; then
			break
		fi
		warn "connection failed (wrong password?); try again"
	done
}

# Best-effort SMART health check before erasing. USB bridges often expose no
# SMART data; that is a warning, never a failure.
smart_check() {
	local disk=$1 out rc=0

	command -v smartctl >/dev/null 2>&1 || return 0
	log "reading SMART health of $disk"
	out=$(smartctl -H -A "$disk" 2>&1) || rc=$?

	if ((rc & 2)); then
		warn "SMART data unavailable for $disk (USB bridge or permission)"
		return 0
	fi
	if grep -q 'FAILED!' <<<"$out"; then
		warn "SMART reports FAILED overall health on $disk"
	fi
	if ((rc & 8)); then
		warn "SMART reports a failing attribute on $disk"
	elif ((rc & 4)); then
		warn "SMART reports an attribute below threshold on $disk"
	fi
	awk '/Reallocated_Sector_Ct|Current_Pending_Sector|Offline_Uncorrectable/ {
		if ($NF + 0 > 0) print "SMART: " $0
	}' <<<"$out" | while IFS= read -r line; do
		warn "$line"
	done
}

rank_mirrors_run() { cachyos-rate-mirrors; }

# Rank the Arch, CachyOS, v3 and v4 mirror lists once. The ranked lists are
# copied into the target by sync_live_mirrorlists, so the installed system
# never has to rank mirrors itself. Failure is never fatal.
rank_mirrors() {
	if [[ $NO_RANK -eq 1 ]]; then
		log "mirror ranking disabled by --no-rank"
		return 0
	fi
	if [[ $DRY_RUN -eq 1 ]]; then
		log "dry run: skipping mirror ranking"
		return 0
	fi
	if ! command -v cachyos-rate-mirrors >/dev/null 2>&1; then
		warn "cachyos-rate-mirrors not found; keeping the bundled mirror lists"
		return 0
	fi
	if ! ui_spin "ranking Arch and CachyOS mirrors" rank_mirrors_run; then
		warn "mirror ranking failed; keeping the bundled mirror lists"
	fi
}

# Disks that can hold a secrets archive. The target disk is filtered out by the
# caller. Only the filesystems the live kernel mounts without extra packages.
archive_device_items() {
	lsblk --json --paths --output NAME,SIZE,FSTYPE,LABEL,TYPE,MOUNTPOINT,MODEL,SERIAL,PKNAME |
		jq -r '
			def walk: ., (.children[]? | walk);
			[.blockdevices[] | walk] as $all
			| ($all | map(select(.type == "disk") | {key: .name, value: (.model // "")}) | from_entries) as $models
			| $all[]
			| select(.type == "part" or .type == "disk" or .type == "dm")
			| select(.type == "dm" or (.fstype != null and .fstype != ""))
			| select(.type == "dm" or (.fstype | test("^(vfat|exfat|ntfs|ntfs3|ext[234])$")))
			| [.name, .size, .fstype, (.label // ""), (.mountpoint // ""),
			   ((.pkname // .name) as $parent | $models[$parent] // "")] | @tsv'
}

archive_device_menu() {
	local name size fstype label mountpoint model
	while IFS=$'\t' read -r name size fstype label mountpoint model; do
		[[ -n $name ]] || continue
		[[ $name == "$DISK"* ]] && continue
		printf '%s\t%s  %s  %-8s %s' \
			"$name" "$size" "$fstype" "${label:--}" "${model:--}"
		if [[ -n $mountpoint ]]; then
			printf '  mounted at %s' "$mountpoint"
		fi
		printf '\n'
	done < <(archive_device_items)
}

pick_archive_from_devices() {
	if [[ $DRY_RUN -eq 1 ]]; then
		log "dry run: skipping archive browsing"
		return 0
	fi

	local -a items=()
	mapfile -t items < <(archive_device_menu)
	if [[ ${#items[@]} -eq 0 ]]; then
		warn "no removable disks with a supported filesystem found"
		return 1
	fi

	local dev mountpoint existing
	dev=$(ui_menu "Select the disk that holds the secrets archive" \
		'lsblk --paths --output NAME,SIZE,FSTYPE,LABEL,MODEL,SERIAL,MOUNTPOINT {1}' "${items[@]}") ||
		return 1
	[[ -n $dev ]] || return 1

	existing=$(lsblk -rno MOUNTPOINT "$dev" | head -1)
	if [[ -n $existing ]]; then
		mountpoint=$existing
	else
		mountpoint=$(mktemp -d /run/archiso-secrets.XXXXXX)
		local err
		err=$(mktemp)
		if ! mount -o ro "$dev" "$mountpoint" 2>"$err"; then
			warn "cannot mount $dev read-only: $(tr '\n' ' ' <"$err")"
			rm -f -- "$err"
			rmdir -- "$mountpoint" 2>/dev/null || true
			return 1
		fi
		rm -f -- "$err"
		ARCHIVE_MOUNT=$mountpoint
	fi

	local -a files=()
	mapfile -t files < <(find "$mountpoint" -maxdepth 4 -type f -name '*.gpg' -print 2>/dev/null | sort)
	if [[ ${#files[@]} -eq 0 ]]; then
		mapfile -t files < <(find "$mountpoint" -maxdepth 4 -type f \
			! -name '*.sha256' -size +1k -print 2>/dev/null | sort)
	fi
	if [[ ${#files[@]} -eq 0 ]]; then
		warn "no files found on $dev"
		cleanup_archive_mount
		return 1
	fi

	local -a choices=()
	local file size
	for file in "${files[@]}"; do
		size=$(stat -c '%s' "$file")
		choices+=("$(printf '%s\t%s (%s bytes)\n' "$file" "${file#"$mountpoint"/}" "$size")")
	done

	local chosen
	chosen=$(ui_multiselect "Select the archives (Tab toggles; base and machine can both be picked)" \
		'ls -lh {1}; echo; if [ -f {1}.sha256 ]; then echo "checksum file present"; else echo "no checksum file"; fi' \
		"${choices[@]}") || {
		cleanup_archive_mount
		return 1
	}
	printf '%s' "$chosen"
}

choose_archive() {
	if ! tui_available; then
		printf '\nRestore an encrypted secrets archive now? Leave empty to skip.\n' >&2
		printf 'Archive path: ' >&2
		read -r archive || true
		printf '%s' "$archive"
		return
	fi

	local choice
	choice=$(ui_menu "Restore personal secrets from encrypted archives?" "" \
		$'browse\tBrowse attached disks and pick base and/or machine archives' \
		$'type\tType one archive path' \
		$'skip\tSkip secrets') || return 0

	case $choice in
	browse) pick_archive_from_devices ;;
	type) ui_input "Archive path (empty to skip):" "/path/to/secrets.tar.gz.gpg" || true ;;
	skip) return 0 ;;
	esac
}

verify_installation() {
	local mountpoint=$1 profile=$2
	local kernel

	if [[ $DRY_RUN -eq 1 ]]; then
		log "dry run: skipping installation verification"
		return 0
	fi

	log "verifying the installation"
	kernel=$(kernel_name "$profile" "$REPO_ROOT")
	arch-chroot "$mountpoint" pacman -Q "$kernel" >/dev/null 2>&1 ||
		die "verification: kernel package not installed: $kernel"
	arch-chroot "$mountpoint" getent passwd "$TARGET_USER" >/dev/null 2>&1 ||
		die "verification: user missing in target: $TARGET_USER"
	[[ -s "$mountpoint/etc/fstab" ]] || die "verification: /etc/fstab is missing"
	[[ -s "$mountpoint/etc/hostname" ]] || die "verification: /etc/hostname is missing"
	[[ -s "$mountpoint/etc/dconf/db/local" ]] ||
		die "verification: dconf system database is missing"
	if ! find "$mountpoint/boot/EFI/Linux" -type f -name '*.efi' -print -quit 2>/dev/null |
		grep -q .; then
		die "verification: no unified kernel image in /boot/EFI/Linux"
	fi
	log "verification passed"
}

copy_install_log() {
	local mountpoint=$1

	[[ $DRY_RUN -eq 0 ]] || return 0
	[[ -s $INSTALL_LOG ]] || return 0
	run install -Dm600 "$INSTALL_LOG" "$mountpoint/var/log/archiso-install.log"
}

main() {
	if [[ $DRY_RUN -eq 1 ]]; then
		warn "dry run: no disk will be modified"
	else
		require_root
	fi
	require_uefi
	local tool
	for tool in sgdisk partprobe mkfs.fat mkfs.ext4 pacstrap arch-chroot genfstab blkid efibootmgr; do
		if command -v "$tool" >/dev/null 2>&1; then
			continue
		fi
		if [[ $DRY_RUN -eq 1 ]]; then
			warn "missing tool for a real run: $tool"
		else
			die "missing command: $tool"
		fi
	done

	tui_init
	ui_banner "Arch/CachyOS installer" \
		"One image for both machines. Choose the profile, then the target disk."

	if check_network; then
		log "network: online"
	else
		warn "network: offline"
		ensure_network
	fi

	select_profile
	awk -F: -v user="$TARGET_USER" '$1 == user { found = 1 } END { exit !found }' \
		"$REPO_ROOT/common/users.txt" || die "user not declared in common/users.txt: $TARGET_USER"
	prompt_passwords
	select_disk

	validate_whole_disk "$DISK"
	smart_check "$DISK"
	ensure_network

	local esp root
	esp=$(partition_path "$DISK" 1)
	root=$(partition_path "$DISK" 2)

	printf '\n' >&2
	printf 'Target disk : %s\n' "$DISK" >&2
	printf 'Profile     : %s\n' "$PROFILE" >&2
	printf 'User        : %s\n' "$TARGET_USER" >&2
	printf 'ESP         : %s (FAT32, 1 GiB, mounted at /boot)\n' "$esp" >&2
	printf 'Root        : %s (ext4, rest of disk)\n' "$root" >&2
	printf '\n' >&2
	printf 'This erases the partition table and all data on %s.\n' "$DISK" >&2
	printf 'There is no undo.\n' >&2
	confirm_destructive "Destructive operation confirmed for $DISK." "$(basename "$DISK")"

	rank_mirrors

	if findmnt --mountpoint "$MOUNTPOINT" >/dev/null 2>&1; then
		die "$MOUNTPOINT is already mounted; unmount it first"
	fi

	ui_step "partitioning and formatting $DISK"
	partition_disk "$DISK"
	esp=$PARTITION_ESP
	root=$PARTITION_ROOT
	[[ -n $esp && -n $root ]] || die "partitioning did not report devices"

	ui_step "mounting the target"
	run mount "$root" "$MOUNTPOINT"
	run mount --mkdir "$esp" "$MOUNTPOINT/boot"

	ui_step "installing repository packages"
	ui_run_progress "installing repository packages" \
		install_repository_packages "$MOUNTPOINT" "$PROFILE" "$REPO_ROOT" ||
		die "package installation failed"
	if [[ $DRY_RUN -eq 0 ]]; then
		[[ -x "$MOUNTPOINT/usr/bin/pacman" ]] ||
			die "package installation did not populate the target (pacman missing)"
	fi
	ui_step "applying system configuration"
	ui_spin "applying system configuration" \
		apply_configuration "$MOUNTPOINT" "$PROFILE" "$REPO_ROOT" "$DISK" ||
		die "system configuration failed"
	ui_step "creating users and home directories"
	sync_live_mirrorlists "$MOUNTPOINT"
	ensure_declared_groups "$MOUNTPOINT" "$REPO_ROOT"
	create_users "$MOUNTPOINT" "$REPO_ROOT"
	enable_installer_sudo "$MOUNTPOINT"
	create_home_dirs "$MOUNTPOINT" "$REPO_ROOT" "$TARGET_USER"
	ui_step "installing development toolchains"
	configure_go_env "$MOUNTPOINT" "$TARGET_USER"
	ui_spin "installing Rust toolchains" \
		configure_rust_toolchains "$MOUNTPOINT" "$TARGET_USER" ||
		die "Rust toolchain installation failed"
	ui_step "building local packages from packages/"
	ui_run_progress "building local packages from packages/" \
		install_local_packages "$MOUNTPOINT" "$REPO_ROOT" "$TARGET_USER" ||
		die "local package build failed"
	ui_step "installing AUR packages"
	ui_run_progress "installing AUR packages" \
		install_aur_packages "$MOUNTPOINT" "$PROFILE" "$REPO_ROOT" "$TARGET_USER" ||
		die "AUR package installation failed"
	ui_step "installing dotfiles, browser defaults and bootstrap"
	install_dotfiles "$MOUNTPOINT" "$REPO_ROOT" "$TARGET_USER"
	ui_run_progress "bootstrapping dotfiles" \
		install_dotfile_bootstrap "$MOUNTPOINT" "$TARGET_USER" ||
		warn "dot-bootstrap failed; run ~/.files/bin/dot-bootstrap after first boot"
	disable_installer_sudo "$MOUNTPOINT"
	configure_browser_defaults "$MOUNTPOINT" "$TARGET_USER"
	ui_step "enabling services"
	enable_services "$MOUNTPOINT" "$PROFILE" "$REPO_ROOT"
	# Keep the command for manual use, but do not re-rank mirrors in the
	# background on the 1st/11th/21st.
	run arch-chroot "$MOUNTPOINT" systemctl mask cachyos-rate-mirrors.timer
	ui_step "building the unified kernel image"
	ui_spin "building the unified kernel image" build_uki "$MOUNTPOINT" ||
		die "unified kernel image build failed"
	ui_step "creating the UEFI boot entry"
	create_boot_entry "$MOUNTPOINT" "$PROFILE" "$REPO_ROOT" "$DISK"
	ui_step "verifying the installation"
	verify_installation "$MOUNTPOINT" "$PROFILE"

	ui_step "restoring secrets"
	local archives archive rc
	archives=$(choose_archive) || true
	if [[ -n $archives ]]; then
		while IFS= read -r archive; do
			[[ -n $archive ]] || continue
			rc=0
			"$SCRIPT_DIR/restore-secrets.sh" --root "$MOUNTPOINT" \
				--user "$TARGET_USER" --kind auto "$archive" || rc=$?
			case $rc in
			0) ;;
			3) warn "skipping machine archive for another host: $archive" ;;
			4) warn "machine secrets restore failed; continuing: $archive" ;;
			*) die "secrets restore failed: $archive" ;;
			esac
		done <<<"$archives"
	fi

	copy_install_log "$MOUNTPOINT"
	run umount -R "$MOUNTPOINT"

	ui_step "installation finished for $PROFILE"
	if [[ $DRY_RUN -eq 0 ]]; then
		touch /run/installer-finished
	fi
	log "installation finished for profile $PROFILE"
	log "remove the installation media and reboot"
	if tui_available; then
		ui_phase "Installation finished for $PROFILE. Remove the media and reboot."
	fi
}

main "$@"
