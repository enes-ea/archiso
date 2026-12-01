#!/usr/bin/env bash
# Restore a secrets archive into a target system.
#
# Two archive kinds:
#   base     portable: GPG, gopass, gh
#   machine  this host only: ~/.ssh and the Tailscale node state
#
# The kind is read from the encrypted META file, so a base archive can never
# write SSH or Tailscale data, and a machine archive can never write gpg/gopass.
#
# Runs on the live ISO as root, or against a mounted target root.
#
# Usage: restore-secrets.sh --user NAME [--root DIR] [--kind auto|base|machine]
#                           [--force] ARCHIVE
#
# Environment:
#   PASSPHRASE_FILE  Read the passphrase from this file (tests only).
set -Eeuo pipefail
umask 077

# Machine-kind failures exit 4 so the installer can warn and continue.
# shellcheck disable=SC2154 # rc is assigned inside the trap.
trap 'rc=$?; if [[ ${RESTORE_KIND:-} == machine ]]; then exit 4; fi; exit "$rc"' ERR

if [[ -z ${GPG_TTY:-} ]]; then
	# The installer may run with stdin redirected, so ask the controlling
	# terminal directly instead of testing fd 0.
	if GPG_TTY=$(tty </dev/tty 2>/dev/null) && [[ -n $GPG_TTY ]]; then
		export GPG_TTY
	fi
fi

readonly PROG=${0##*/}
readonly BASE_HOME_PATHS=(.gnupg .local/share/gopass .config/gopass .config/gh)
readonly MACHINE_HOME_PATHS=(.ssh)
readonly STATE_NAME=var/lib/tailscale/tailscaled.state

# Set once the archive kind is known. Machine failures then exit 4 so the
# installer can warn and continue; base failures abort.
RESTORE_KIND=

die() {
	printf '%s: error: %s\n' "$PROG" "$*" >&2
	if [[ $RESTORE_KIND == machine ]]; then
		exit 4
	fi
	exit 1
}
info() { printf '%s: %s\n' "$PROG" "$*" >&2; }

usage() {
	cat >&2 <<'EOF'
Usage: restore-secrets.sh --user NAME [--root DIR] [--kind auto|base|machine]
                          [--force] ARCHIVE

  --user NAME   Target account that receives the files.
  --root DIR    Mounted target root. Default: /
  --kind        Expected archive kind. Default: auto (read from META).
  --force       Overwrite existing paths and accept a hostname mismatch.
  ARCHIVE       Encrypted archive created by backup.sh.
EOF
}

TARGET_ROOT=/
TARGET_USER=
KIND_REQUEST=auto
FORCE=0
ARCHIVE=

while [[ $# -gt 0 ]]; do
	case $1 in
	--user)
		TARGET_USER=${2:-}
		shift 2
		;;
	--root)
		TARGET_ROOT=${2:-}
		shift 2
		;;
	--kind)
		KIND_REQUEST=${2:-}
		shift 2
		;;
	--force)
		FORCE=1
		shift
		;;
	-h | --help)
		usage
		exit 0
		;;
	--)
		shift
		break
		;;
	-*)
		usage
		exit 64
		;;
	*)
		ARCHIVE=$1
		shift
		;;
	esac
done

case $KIND_REQUEST in
auto | base | machine) ;;
*)
	usage
	exit 64
	;;
esac

[[ -n $TARGET_USER ]] || { usage; exit 64; }
[[ -n $ARCHIVE ]] || { usage; exit 64; }
[[ -f $ARCHIVE ]] || die "archive not found: $ARCHIVE"
[[ -d $TARGET_ROOT ]] || die "target root not found: $TARGET_ROOT"

if [[ $EUID -ne 0 && ${ALLOW_UNPRIVILEGED:-0} != 1 ]]; then
	die "must run as root"
fi

passwd_file="$TARGET_ROOT/etc/passwd"
[[ -f $passwd_file ]] || die "no passwd database under $TARGET_ROOT"

entry=$(awk -F: -v user="$TARGET_USER" '$1 == user { print $3 ":" $4 ":" $6; exit }' "$passwd_file")
[[ -n $entry ]] || die "user not found in target system: $TARGET_USER"

IFS=: read -r uid gid home <<<"$entry"
[[ -n $home && $home != / ]] || die "refusing to restore into $home"
target_home="${TARGET_ROOT%/}$home"
[[ -d $target_home ]] || die "target home does not exist: $target_home"

workdir=$(mktemp -d)
cleanup() { rm -rf -- "$workdir"; }
trap cleanup EXIT

readonly plain="$workdir/archive.tar.gz"

# Ask for the passphrase ourselves instead of letting gpg spawn pinentry.
# pinentry-curses on the live console drops characters while its dialog
# redraws, which made long passphrases fail. --pinentry-mode loopback with a
# passphrase on stdin never touches a pinentry UI.
decrypt_archive() {
	local attempt rc passphrase tty=/dev/tty

	if [[ -n ${PASSPHRASE_FILE:-} ]]; then
		[[ -r $PASSPHRASE_FILE ]] || die "cannot read PASSPHRASE_FILE"
		gpg --decrypt --batch --pinentry-mode loopback \
			--passphrase-file "$PASSPHRASE_FILE" --no-symkey-cache \
			--output "$plain" "$ARCHIVE"
		return
	fi

	# stdin is often a pipe or the installer's own prompt by the time this
	# runs. Read from the controlling terminal so the passphrase is captured
	# in full; fall back to gpg's pinentry when there is no terminal at all.
	if [[ ! -r $tty || ! -w $tty ]]; then
		gpg --decrypt --no-symkey-cache --output "$plain" "$ARCHIVE"
		return
	fi

	for attempt in 1 2 3; do
		rm -f -- "$plain"
		printf '%s: passphrase for %s: ' "$PROG" "${ARCHIVE##*/}" >"$tty"
		IFS= read -r -s passphrase <"$tty" || {
			printf '\n' >"$tty"
			die "no passphrase entered"
		}
		printf '\n' >"$tty"
		passphrase=${passphrase%$'\r'}
		rc=0
		printf '%s' "$passphrase" |
			gpg --decrypt --batch --pinentry-mode loopback --passphrase-fd 0 \
				--no-symkey-cache --output "$plain" "$ARCHIVE" || rc=$?
		passphrase=
		((rc == 0)) && return 0
		((attempt < 3)) && info "decryption failed, attempt $attempt of 3"
	done
	return 1
}

if [[ -f "$ARCHIVE.sha256" ]]; then
	info "verifying archive checksum"
	expected=$(cut -d' ' -f1 "$ARCHIVE.sha256")
	actual=$(sha256sum "$ARCHIVE" | cut -d' ' -f1)
	[[ $expected == "$actual" ]] || die "archive checksum does not match $ARCHIVE.sha256"
fi

info "decrypting archive"
decrypt_archive || die "decryption failed"
[[ -f $plain ]] || die "decrypted archive is missing"

tar --list --gzip --file "$plain" >"$workdir/list" || die "cannot list archive"

meta_kind=
meta_host=
mkdir -p "$workdir/meta"
if tar --extract --gzip --file "$plain" --directory "$workdir/meta" META 2>/dev/null; then
	while IFS='=' read -r key value; do
		case $key in
		kind) meta_kind=$value ;;
		host) meta_host=$value ;;
		esac
	done <"$workdir/meta/META"
fi

if [[ -z $meta_kind ]]; then
	has_base=0 has_machine=0
	grep -qE '^\.gnupg(/|$)' "$workdir/list" && has_base=1
	grep -qE '^(\.ssh(/|$)|var/lib/tailscale/tailscaled\.state$)' "$workdir/list" && has_machine=1
	if ((has_base == 1 && has_machine == 1)); then
		die "archive mixes base and machine content; rebuild it with backup.sh"
	elif ((has_base == 1)); then
		meta_kind=base
	elif ((has_machine == 1)); then
		meta_kind=machine
	else
		die "cannot determine archive kind and no META file is present"
	fi
fi

case $meta_kind in
base | machine) ;;
*) die "invalid archive kind in META: $meta_kind" ;;
esac
RESTORE_KIND=$meta_kind

if [[ $KIND_REQUEST != auto && $KIND_REQUEST != "$meta_kind" ]]; then
	die "archive is kind '$meta_kind', requested '$KIND_REQUEST'"
fi

if [[ $meta_kind == machine ]]; then
	target_host=$(head -1 "$TARGET_ROOT/etc/hostname" 2>/dev/null || true)
	if [[ -n $meta_host && -n $target_host && $meta_host != "$target_host" && $FORCE -ne 1 ]]; then
		printf '%s: error: machine archive is for %s but the target is %s; use --force to override\n' \
			"$PROG" "$meta_host" "$target_host" >&2
		exit 3
	fi
fi

if [[ $meta_kind == base ]]; then
	allowed='^(META|\.gnupg|\.local/share/gopass|\.config/gopass|\.config/gh)(/|$)'
	home_paths=("${BASE_HOME_PATHS[@]}")
	root_paths=()
else
	allowed='^(META|\.ssh(/|$)|var/lib/tailscale/tailscaled\.state$)'
	home_paths=("${MACHINE_HOME_PATHS[@]}")
	root_paths=("$STATE_NAME")
fi

unexpected=$(grep -vE "$allowed" "$workdir/list" | head -1 || true)
[[ -z $unexpected ]] || die "archive contains unexpected path: $unexpected"

check_exists() {
	local path=$1
	if [[ -e $path && $FORCE -ne 1 ]]; then
		die "already exists, use --force to overwrite: $path"
	fi
}
for rel in "${home_paths[@]}"; do
	check_exists "$target_home/$rel"
done
for rel in "${root_paths[@]}"; do
	check_exists "$TARGET_ROOT/$rel"
done

mkdir -p "$workdir/tree"
tar --extract --gzip --file "$plain" --directory "$workdir/tree" --no-same-owner ||
	die "cannot extract archive"

for rel in "${home_paths[@]}"; do
	[[ -e $workdir/tree/$rel ]] || continue
	rm -rf -- "${target_home:?}/$rel"
	mkdir -p -- "$(dirname -- "$target_home/$rel")"
	cp -a "$workdir/tree/$rel" "$target_home/$rel"
	chmod 700 "$target_home/$rel"
	if [[ $EUID -eq 0 ]]; then
		chown -R "$uid:$gid" "$target_home/$rel"
	fi
done

for rel in "${root_paths[@]}"; do
	[[ -e $workdir/tree/$rel ]] || continue
	destination="$TARGET_ROOT/$rel"
	rm -rf -- "$destination"
	mkdir -p -- "$(dirname -- "$destination")"
	cp -a "$workdir/tree/$rel" "$destination"
	if [[ $EUID -eq 0 ]]; then
		chown root:root "$(dirname -- "$destination")"
		chown root:root "$destination"
	fi
	chmod 700 "$(dirname -- "$destination")"
	chmod 600 "$destination"
done

if [[ $EUID -eq 0 ]]; then
	chown "$uid:$gid" "$target_home/.local" "$target_home/.config" 2>/dev/null || true
	chown -R "$uid:$gid" "$target_home/.local/share" 2>/dev/null || true
fi

find "$target_home/.gnupg" -type d -exec chmod 700 {} + 2>/dev/null || true
find "$target_home/.ssh" -type f -exec chmod 600 {} + 2>/dev/null || true
find "$target_home/.ssh" -type d -exec chmod 700 {} + 2>/dev/null || true
find "$target_home/.config/gh" -type f -exec chmod 600 {} + 2>/dev/null || true

info "restored kind '$meta_kind': ${home_paths[*]} ${root_paths[*]} into $target_home"
info "verify ownership and permissions before rebooting"
