#!/usr/bin/env bash
# Round-trip test for backup.sh and restore-secrets.sh using disposable data.
# Never touches real keys or the real Tailscale state.
set -Eeuo pipefail
umask 077

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
readonly HERE
REPO=$(dirname -- "$HERE")
readonly REPO

die() { printf 'test: error: %s\n' "$*" >&2; exit 1; }
ok() { printf 'test: ok: %s\n' "$*"; }

work=$(mktemp -d)
cleanup() { rm -rf -- "$work"; }
trap cleanup EXIT

readonly source_home="$work/source"
readonly target_root="$work/target"
readonly passphrase="$work/passphrase"
readonly state="$work/tailscaled.state"
readonly host=testhost

mkdir -p "$source_home/.gnupg/private-keys-v1.d" \
	"$source_home/.ssh" \
	"$source_home/.local/share/gopass/stores/root" \
	"$source_home/.config/gopass" \
	"$source_home/.config/gh"
mkdir -p "$target_root/etc" "$target_root/home/tester"

printf 'DUMMY-PRIVATE-KEY-PAYLOAD\n' >"$source_home/.ssh/id_ed25519"
chmod 600 "$source_home/.ssh/id_ed25519"
printf 'Host alpha\n  HostName 10.0.0.1\n' >"$source_home/.ssh/config"
printf 'LAB_SECRET\n' >"$source_home/.ssh/.env.lab"
printf 'DUMMY-GPG-PAYLOAD\n' >"$source_home/.gnupg/private-keys-v1.d/0000.key"
printf 'DUMMY-GOPASS-PAYLOAD\n' >"$source_home/.local/share/gopass/stores/root/test.gpg"
printf 'path: /home/tester/.local/share/gopass/stores/root\n' >"$source_home/.config/gopass/config.yml"
printf 'github.com:\n    oauth_token: dummy-token\n' >"$source_home/.config/gh/hosts.yml"
printf 'DUMMY-TAILSCALE-STATE\n' >"$state"
chmod 600 "$state"

printf 'not-a-real-passphrase\n' >"$passphrase"
chmod 600 "$passphrase"
printf 'tester:x:1000:1000::/home/tester:/bin/bash\n' >"$target_root/etc/passwd"
printf '%s\n' "$host" >"$target_root/etc/hostname"

backup() {
	local kind=$1 output=$2
	SOURCE_HOME=$source_home PASSPHRASE_FILE=$passphrase ALLOW_UNPRIVILEGED=1 \
		TAILSCALE_STATE=$state ARCHIVE_HOST=$host \
		"$REPO/secrets/backup.sh" "$kind" "$output" >/dev/null 2>&1 ||
		die "backup failed: $kind"
}

restore() {
	local archive=$1
	shift
	ALLOW_UNPRIVILEGED=1 PASSPHRASE_FILE=$passphrase \
		"$REPO/installer/restore-secrets.sh" --root "$target_root" --user tester "$@" "$archive"
}

base_archive="$work/secrets-base.tar.gz.gpg"
machine_archive="$work/secrets-machine.tar.gz.gpg"

backup base "$base_archive"
[[ -s $base_archive ]] || die "base archive missing"
[[ $(stat -c '%a' "$base_archive") == 600 ]] || die "base archive mode is not 600"
[[ -s $base_archive.sha256 ]] || die "base checksum missing"
ok "base archive created with mode 600 and checksum"

if grep -aq 'DUMMY-PRIVATE-KEY-PAYLOAD' "$base_archive"; then
	die "base archive contains plaintext"
fi
ok "base archive contains no plaintext"

restore "$base_archive" --kind base >/dev/null 2>&1 || die "base restore failed"
for rel in .ssh/id_ed25519 .gnupg/private-keys-v1.d/0000.key \
	.local/share/gopass/stores/root/test.gpg .config/gopass/config.yml .config/gh/hosts.yml; do
	if [[ $rel == .ssh/* ]]; then
		continue
	fi
	cmp -s "$source_home/$rel" "$target_root/home/tester/$rel" || die "content mismatch: $rel"
done
[[ ! -e $target_root/home/tester/.ssh ]] || die "base restore wrote .ssh"
ok "base restore wrote only portable data"

if restore "$base_archive" --kind base >/dev/null 2>&1; then
	die "base restore overwrote without --force"
fi
ok "base restore refuses to overwrite"

if restore "$base_archive" --kind machine >/dev/null 2>&1; then
	die "base archive accepted as machine"
fi
ok "cross-kind base archive rejected"

backup machine "$machine_archive"
[[ -s $machine_archive ]] || die "machine archive missing"

if grep -aq 'DUMMY-TAILSCALE-STATE' "$machine_archive"; then
	die "machine archive contains plaintext"
fi

restore "$machine_archive" --kind machine >/dev/null 2>&1 || die "machine restore failed"
cmp -s "$source_home/.ssh/id_ed25519" "$target_root/home/tester/.ssh/id_ed25519" ||
	die "SSH key mismatch"
cmp -s "$source_home/.ssh/config" "$target_root/home/tester/.ssh/config" ||
	die "SSH config mismatch"
cmp -s "$state" "$target_root/var/lib/tailscale/tailscaled.state" ||
	die "tailscale state mismatch"
[[ $(stat -c '%a' "$target_root/var/lib/tailscale/tailscaled.state") == 600 ]] ||
	die "tailscale state mode is not 600"
[[ $(stat -c '%a' "$target_root/home/tester/.ssh") == 700 ]] ||
	die ".ssh mode is not 700"
[[ $(stat -c '%a' "$target_root/home/tester/.ssh/id_ed25519") == 600 ]] ||
	die "SSH key mode is not 600"
ok "machine restore wrote SSH and tailscale state"

# A machine archive from another host must be refused with exit code 3.
other_root="$work/other"
mkdir -p "$other_root/etc" "$other_root/home/tester"
cp "$target_root/etc/passwd" "$other_root/etc/passwd"
printf 'otherhost\n' >"$other_root/etc/hostname"
rc=0
ALLOW_UNPRIVILEGED=1 PASSPHRASE_FILE=$passphrase \
	"$REPO/installer/restore-secrets.sh" --root "$other_root" --user tester --kind machine "$machine_archive" \
	>/dev/null 2>&1 || rc=$?
[[ $rc -eq 3 ]] || die "hostname mismatch exit code was $rc, expected 3"
[[ ! -e $other_root/home/tester/.ssh ]] || die "mismatched machine archive wrote files"
ok "machine archive hostname guard"

printf 'test: all checks passed\n'
