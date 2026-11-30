#!/usr/bin/env bash
# Create an encrypted archive of personal secrets.
#
# Two archive kinds:
#   base     portable account data: GPG, gopass and GitHub CLI auth
#   machine  this machine only: ~/.ssh and the Tailscale node state
#
# Usage: backup.sh base|machine OUTPUT
#
# Run the machine kind with sudo: the Tailscale state is root-owned.
#
# Environment:
#   SOURCE_HOME      Home directory to read from. Default: $HOME.
#   TAILSCALE_STATE  State file to read. Default: /var/lib/tailscale/tailscaled.state
#   PASSPHRASE_FILE  Read the passphrase from this file (tests only).
set -Eeuo pipefail
umask 077

if [[ -z ${GPG_TTY:-} && -t 0 ]]; then
	GPG_TTY=$(tty)
	export GPG_TTY
fi

readonly PROG=${0##*/}
readonly BASE_PATHS=(.gnupg .local/share/gopass .config/gopass .config/gh)
readonly MACHINE_HOME_PATHS=(.ssh)
readonly STATE_NAME=var/lib/tailscale/tailscaled.state

die() { printf '%s: error: %s\n' "$PROG" "$*" >&2; exit 1; }
info() { printf '%s: %s\n' "$PROG" "$*" >&2; }
warn() { printf '%s: warning: %s\n' "$PROG" "$*" >&2; }

usage() {
	cat >&2 <<'EOF'
Usage: backup.sh base|machine OUTPUT

  base     Portable secrets: GPG, gopass and gh. Use on any machine.
  machine  This machine only: ~/.ssh and the Tailscale node state.

Writes an AES256-encrypted archive to OUTPUT. The passphrase is read from the
terminal, or from PASSPHRASE_FILE when set.
EOF
}

[[ $# -eq 2 ]] || { usage; exit 64; }
readonly KIND=$1
readonly OUTPUT=$2
case $KIND in
base | machine) ;;
*)
	usage
	exit 64
	;;
esac
[[ $OUTPUT != -* ]] || { usage; exit 64; }
[[ -n $OUTPUT ]] || { usage; exit 64; }
[[ ! -e $OUTPUT ]] || die "refusing to overwrite existing file: $OUTPUT"

if [[ -n ${SOURCE_HOME:-} ]]; then
	readonly SOURCE_HOME
else
	# sudo resets HOME to /root; back up the invoking user's home instead.
	if [[ -n ${SUDO_USER:-} ]]; then
		SOURCE_HOME=$(getent passwd "$SUDO_USER" | cut -d: -f6)
	else
		SOURCE_HOME=$HOME
	fi
	readonly SOURCE_HOME
fi
[[ -d $SOURCE_HOME ]] || die "source home is not a directory: $SOURCE_HOME"

readonly TAILSCALE_STATE=${TAILSCALE_STATE:-/var/lib/tailscale/tailscaled.state}

meta_dir=$(mktemp -d)
restart_tailscaled=0
cleanup() {
	rm -rf -- "$meta_dir"
	if [[ $restart_tailscaled -eq 1 ]]; then
		systemctl start tailscaled >/dev/null 2>&1 || true
	fi
}
trap cleanup EXIT

home_paths=()
root_paths=()
case $KIND in
base)
	for rel in "${BASE_PATHS[@]}"; do
		[[ -e "$SOURCE_HOME/$rel" ]] && home_paths+=("$rel")
	done
	;;
machine)
	for rel in "${MACHINE_HOME_PATHS[@]}"; do
		[[ -e "$SOURCE_HOME/$rel" ]] && home_paths+=("$rel")
	done
	if [[ -r $TAILSCALE_STATE && ( $EUID -eq 0 || ${ALLOW_UNPRIVILEGED:-0} == 1 ) ]]; then
		install -Dm600 -- "$TAILSCALE_STATE" "$meta_dir/$STATE_NAME"
		root_paths+=("$STATE_NAME")
	elif [[ -e $TAILSCALE_STATE ]]; then
		warn "cannot read $TAILSCALE_STATE; run with sudo to include it"
	fi
	;;
esac

if [[ ${#home_paths[@]} -eq 0 && ${#root_paths[@]} -eq 0 ]]; then
	die "nothing to back up for kind $KIND under $SOURCE_HOME"
fi

# A clean snapshot of the node state; the trap restarts it on exit.
if [[ $KIND == machine && $EUID -eq 0 ]] &&
	command -v systemctl >/dev/null 2>&1 &&
	systemctl is-active --quiet tailscaled 2>/dev/null; then
	info "stopping tailscaled for a clean state snapshot"
	if systemctl stop tailscaled >/dev/null 2>&1; then
		restart_tailscaled=1
		if [[ -r $TAILSCALE_STATE ]]; then
			install -Dm600 -- "$TAILSCALE_STATE" "$meta_dir/$STATE_NAME"
			root_paths=("$STATE_NAME")
		fi
	fi
fi

printf 'version=1\nkind=%s\nhost=%s\ncreated=%s\n' \
	"$KIND" "$([[ $KIND == machine ]] && echo "${ARCHIVE_HOST:-$(hostname)}" || true)" \
	"$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$meta_dir/META"

gpg_args=(
	--symmetric
	--cipher-algo AES256
	--s2k-digest-algo SHA512
	--s2k-count 65011712
	--no-symkey-cache
	--output "$OUTPUT"
)
if [[ -n ${PASSPHRASE_FILE:-} ]]; then
	[[ -r $PASSPHRASE_FILE ]] || die "cannot read PASSPHRASE_FILE"
	gpg_args+=(--batch --pinentry-mode loopback --passphrase-file "$PASSPHRASE_FILE")
fi

info "kind: $KIND"
info "sources: ${home_paths[*]} ${root_paths[*]}"
info "output: $OUTPUT"

tar_args=(
	--create
	--gzip
	--file -
	--exclude 'S.*'
	--exclude '*.lock'
	--exclude '.#*'
	--exclude '*.tmp'
	--exclude 'agent'
	--exclude 'sockets'
	--exclude 'known_hosts.old'
)
for rel in "${home_paths[@]}"; do
	tar_args+=(-C "$SOURCE_HOME" "$rel")
done
# META and staged root-owned paths live under meta_dir.
tar_args+=(-C "$meta_dir" META)
for rel in "${root_paths[@]}"; do
	tar_args+=(-C "$meta_dir" "$rel")
done

tar "${tar_args[@]}" | gpg "${gpg_args[@]}"

[[ -s $OUTPUT ]] || die "archive was not created"
chmod 600 "$OUTPUT"

sha256sum "$OUTPUT" >"$OUTPUT.sha256"
chmod 600 "$OUTPUT" "$OUTPUT.sha256"

# Keep the archive writable by the invoking user when run through sudo.
if [[ -n ${SUDO_USER:-} && -n ${SUDO_UID:-} && -n ${SUDO_GID:-} ]]; then
	chown "$SUDO_UID:$SUDO_GID" "$OUTPUT" "$OUTPUT.sha256" 2>/dev/null || true
fi

info "archive: $(stat -c '%s bytes' "$OUTPUT")"
info "checksum: $(cut -d' ' -f1 "$OUTPUT.sha256")"
