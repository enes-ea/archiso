#!/usr/bin/env bash
# Interactive installer UI. fzf for lists and previews, gum for input,
# confirmation and styling. Sourced by install.sh, never executed directly.
#
# Everything degrades to the plain line prompts when stdin/stdout is not a TTY
# or fzf/gum are missing. The destructive confirmation deliberately stays a
# typed answer and is not implemented here.

TUI_ENABLED=0
UI_LOG=${UI_LOG:-/tmp/archiso-install-ui.log}
readonly UI_SPINNER_FRAMES=('-' "\\" '|' '/')

tui_init() {
	[[ -t 0 && -t 1 ]] || return 0
	command -v fzf >/dev/null 2>&1 || return 0
	command -v gum >/dev/null 2>&1 || return 0
	case ${TERM:-dumb} in
	dumb | '') return 0 ;;
	esac

	# gum 2.0.2 panics on a 0x0 or tiny pty. Only enable the full-screen UI
	# when the terminal actually has a usable size.
	local rows cols
	read -r rows cols < <(stty size 2>/dev/null) || true
	[[ ${rows:-0} -ge 10 && ${cols:-0} -ge 40 ]] || return 0

	# Needed so the progress parser's while-loop can update its counters in
	# the current shell instead of a subshell.
	shopt -s lastpipe

	TUI_ENABLED=1
	# 16-color palette and ASCII borders: readable on the linux console,
	# over serial and through SSH. No Nerd Font glyphs.
	export FZF_DEFAULT_OPTS='--height=100% --layout=reverse --info=inline --border=sharp --pointer=> --marker=* --cycle --color=fg:white,bg:black,hl:cyan,fg+:white,bg+:blue,hl+:cyan,info:yellow,prompt:green,pointer:magenta,marker:green,spinner:magenta,header:yellow,border:blue'
	: >"$UI_LOG"
}

tui_available() { [[ $TUI_ENABLED -eq 1 ]]; }

ui_banner() {
	local title=$1 subtitle=${2:-}

	tui_available || return 0
	printf '\n' >&2
	gum style --border normal --border-foreground 4 --foreground 7 \
		--padding '0 2' --bold "$title" >&2
	if [[ -n $subtitle ]]; then
		printf '  %s\n' "$subtitle" >&2
	fi
	printf '\n' >&2
}

# ui_menu <header> <preview-command> <item...>
#
# Items are "value<TAB>label" lines. The value is printed on success. The
# preview command receives the selected value in fzf's {1}. Returns non-zero
# when the user cancels.
ui_menu() {
	local header=$1 preview=$2
	shift 2

	local -a args=(
		--header "$header"
		--prompt '> '
		--delimiter $'\t'
		--with-nth '2..'
		--no-multi
	)
	if [[ -n $preview ]]; then
		args+=(--preview "$preview" --preview-window 'right,60%,border-left')
	fi

	local result
	result=$(printf '%s\n' "$@" | fzf "${args[@]}") || return 1
	[[ -n $result ]] || return 1
	printf '%s\n' "$result" | cut -f1
}

# ui_multiselect <header> <preview-command> <item...>
#
# Same item format as ui_menu, but Tab toggles entries. Prints one selected
# value per line.
ui_multiselect() {
	local header=$1 preview=$2
	shift 2

	local -a args=(
		--header "$header"
		--prompt '> '
		--delimiter $'\t'
		--with-nth '2..'
		--multi
	)
	if [[ -n $preview ]]; then
		args+=(--preview "$preview" --preview-window 'right,60%,border-left')
	fi

	local result
	result=$(printf '%s\n' "$@" | fzf "${args[@]}") || return 1
	[[ -n $result ]] || return 1
	printf '%s\n' "$result" | cut -f1
}

# ui_input <prompt> [placeholder]. Prints the typed value.
ui_input() {
	local prompt=$1 placeholder=${2:-}

	tui_available || return 1
	gum input --prompt "$prompt " --placeholder "$placeholder"
}

ui_password() {
	tui_available || return 1
	gum input --password --prompt "$1 "
}

ui_confirm() {
	tui_available || return 1
	gum confirm "$1"
}

# Same, but Enter means yes. Use for retry prompts where the default action
# should be to continue rather than abort.
ui_confirm_yes() {
	tui_available || return 1
	gum confirm --default=yes "$1"
}

ui_phase() { printf '\n==> %s\n' "$*" >&2; }

# Overall install progress. Call once per major step; TOTAL_STEPS must match the
# number of calls in install.sh.
TOTAL_STEPS=${TOTAL_STEPS:-15}
STEP=0
ui_step() {
	local label=$1

	STEP=$((STEP + 1))
	if tui_available; then
		printf '\n  [%d/%d] %s\n' "$STEP" "$TOTAL_STEPS" "$label" >&2
	else
		log "[$STEP/$TOTAL_STEPS] $label"
	fi
}

ui_net_rx() {
	awk 'NR > 2 { gsub(":", "", $1); if ($1 != "lo") rx += $2 } END { printf "%d", rx + 0 }' \
		/proc/net/dev 2>/dev/null || printf '0'
}

ui_fmt_rate() {
	local bytes=$1
	if ((bytes >= 1048576)); then
		printf '%d.%dM/s' "$((bytes / 1048576))" \
			"$(((bytes % 1048576) * 10 / 1048576))"
	elif ((bytes >= 1024)); then
		printf '%dK/s' "$((bytes / 1024))"
	else
		printf '%dB/s' "$bytes"
	fi
}

# Read complete new lines appended to UI_LOG into the progress counters.
# shellcheck disable=SC2034 # nameref targets are written here and read by the caller
ui_progress_read() {
	local -n p_total=$1 p_installed=$2 p_downloaded=$3 p_detail=$4 p_last=$5 p_offset=$6
	local LC_ALL=C
	local size chunk complete partial line consumed

	size=$(stat -c %s "$UI_LOG" 2>/dev/null || printf '0')
	((size > p_offset)) || return 0
	chunk=''
	IFS= read -r -d '' chunk < <(
		tail -c +$((p_offset + 1)) "$UI_LOG" | head -c $((size - p_offset))
	) || true
	[[ -n $chunk ]] || return 0
	chunk=${chunk//$'\r'/$'\n'}
	[[ $chunk == *$'\n'* ]] || return 0

	partial=${chunk##*$'\n'}
	complete=${chunk%$'\n'*}
	consumed=$((${#chunk} - ${#partial}))
	p_offset=$((p_offset + consumed))

	while IFS= read -r line; do
		[[ -n $line ]] || continue
		p_last=${line:0:100}
		if [[ $line =~ Package[s]?\ \(([0-9]+)\) ]]; then
			p_total=${BASH_REMATCH[1]}
		elif [[ $line =~ ^installing\ (.+)\.\.\.$ ]]; then
			p_installed=$((p_installed + 1))
			p_detail=${BASH_REMATCH[1]}
		elif [[ $line =~ ^[[:space:]]*([^[:space:]]+)[[:space:]]+downloading\.\.\.$ ]]; then
			p_downloaded=$((p_downloaded + 1))
			p_detail=${BASH_REMATCH[1]}
		fi
	done <<<"$complete"
}

ui_progress_line() {
	local title=$1 total=$2 installed=$3 downloaded=$4 detail=$5 last=$6 speed=$7 frame=$8 cols=$9
	local width pct filled fill empty line rate avail maxline count verb

	((cols < 40)) && cols=40
	if ((cols >= 100)); then
		width=20
	elif ((cols >= 80)); then
		width=16
	else
		width=10
	fi

	if ((total > 0)); then
		if ((installed > 0)); then
			count=$installed
			verb=installing
		elif ((downloaded > 0)); then
			count=$downloaded
			verb=downloading
		else
			count=0
			verb=preparing
		fi
		((count > total)) && count=$total
		pct=$((count * 100 / total))
		filled=$((count * width / total))
		((filled > width)) && filled=$width
		fill=$(printf '%*s' "$filled" '' | tr ' ' '#')
		empty=$(printf '%*s' "$((width - filled))" '' | tr ' ' '-')
		line=$(printf '[%s] %3d%% %d/%d %s %s' \
			"$fill$empty" "$pct" "$count" "$total" "$verb" "$detail")
	else
		line=$(printf '%s %s' "$frame" "$last")
	fi

	rate=''
	((speed > 0)) && rate=" $(ui_fmt_rate "$speed")"
	avail=$((cols - 1))
	maxline=$((avail - ${#rate}))
	((maxline < 10)) && maxline=10
	line=${line:0:maxline}
	printf '\r\033[2K%s%s' "$line" "$rate"
}

# ui_run_progress <title> <command...>
#
# Runs the command in the background, tails its output into a percentage bar,
# and samples /proc/net/dev for an accumulated download rate. pacman's
# "Package (N)" header and "installing <pkg>..." lines drive the bar; other
# steps fall back to the latest output line. Only use it for steps that do not
# return values through shell variables.
# shellcheck disable=SC2034 # offset is passed by name to ui_progress_read
ui_run_progress() {
	local title=$1
	shift
	local -a cmd=("$@")
	local rc=0 total=0 installed=0 downloaded=0 detail='' last='' offset=0
	local start_rx start_s now elapsed speed=0 i=0 cols

	if [[ $TUI_ENABLED -ne 1 ]]; then
		log "$title"
		if "${cmd[@]}" 2>&1 | tee -a "$UI_LOG" >&2; then
			rc=0
		else
			rc=$?
		fi
		return "$rc"
	fi

	cols=$(tput cols 2>/dev/null || printf '80')
	[[ $cols =~ ^[0-9]+$ ]] || cols=80
	printf '\n' >&2
	offset=$(stat -c %s "$UI_LOG" 2>/dev/null || printf '0')
	start_rx=$(ui_net_rx)
	start_s=$SECONDS

	"${cmd[@]}" >>"$UI_LOG" 2>&1 &
	local pid=$!
	while kill -0 "$pid" 2>/dev/null; do
		ui_progress_read total installed downloaded detail last offset
		now=$(ui_net_rx)
		elapsed=$((SECONDS - start_s))
		((elapsed < 1)) && elapsed=1
		speed=$(((now - start_rx) / elapsed))
		ui_progress_line "$title" "$total" "$installed" "$downloaded" "$detail" "$last" "$speed" \
			"${UI_SPINNER_FRAMES[i % 4]}" "$cols" >&2
		i=$((i + 1))
		sleep 0.3
	done
	wait "$pid" || rc=$?

	ui_progress_read total installed downloaded detail last offset
	now=$(ui_net_rx)
	elapsed=$((SECONDS - start_s))
	((elapsed < 1)) && elapsed=1
	speed=$(((now - start_rx) / elapsed))
	ui_progress_line "$title" "$total" "$installed" "$downloaded" "$detail" "$last" "$speed" \
		"${UI_SPINNER_FRAMES[i % 4]}" "$cols" >&2
	printf '\r\033[2K' >&2
	if ((rc != 0)); then
		printf '  [failed] %s\n\n' "$title" >&2
		tail -n 30 "$UI_LOG" >&2 || true
	else
		printf '  [ok] %s' "$title" >&2
		((speed > 0)) && printf '  average %s' "$(ui_fmt_rate "$speed")"
		printf '\n' >&2
	fi
	return "$rc"
}

ui_spin() {
	local title=$1
	shift
	local -a cmd=("$@")
	local pid rc=0 i=0

	if [[ $TUI_ENABLED -ne 1 ]]; then
		log "$title"
		"${cmd[@]}" >>"$UI_LOG" 2>&1 || rc=$?
		if ((rc != 0)); then
			printf '\n' >&2
			tail -n 30 "$UI_LOG" >&2 || true
		fi
		return "$rc"
	fi

	log "$title"
	"${cmd[@]}" >>"$UI_LOG" 2>&1 &
	pid=$!
	while kill -0 "$pid" 2>/dev/null; do
		printf '\r\033[2K  %s %s' "${UI_SPINNER_FRAMES[i % 4]}" "$title" >&2
		i=$((i + 1))
		sleep 0.2
	done
	wait "$pid" || rc=$?
	printf '\r\033[2K' >&2
	if ((rc != 0)); then
		printf '  [failed] %s\n\n' "$title" >&2
		tail -n 30 "$UI_LOG" >&2 || true
	else
		printf '  [ok] %s\n' "$title" >&2
	fi
	return "$rc"
}
