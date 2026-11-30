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

ui_phase() { printf '\n==> %s\n' "$*" >&2; }

# Overall install progress. Call once per major step; TOTAL_STEPS must match the
# number of calls in install.sh.
TOTAL_STEPS=${TOTAL_STEPS:-15}
STEP=0
ui_step() {
	local label=$1
	local width=24 filled pct fill empty

	STEP=$((STEP + 1))
	filled=$((STEP * width / TOTAL_STEPS))
	((filled > width)) && filled=$width
	pct=$((STEP * 100 / TOTAL_STEPS))
	fill=$(printf '%*s' "$filled" '' | tr ' ' '#')
	empty=$(printf '%*s' "$((width - filled))" '' | tr ' ' '-')

	if tui_available; then
		printf '\n  [%s] %3d%%  %s\n' "$fill$empty" "$pct" "$label" >&2
	else
		log "[$STEP/$TOTAL_STEPS] $label"
	fi
}

# ui_run_progress <title> <command...>
#
# Streams the command output through a parser. pacman's "Packages (N)" header
# and "installing <pkg>..." lines drive a real percentage bar; other output
# shows the latest line. The full transcript still goes to UI_LOG. Only use it
# for steps that do not return values through shell variables: the command runs
# in a pipeline.
ui_run_progress() {
	local title=$1
	shift
	local -a cmd=("$@")
	local rc=0 width=26 total=0 done=0 detail='' pct filled fill empty i=0

	if [[ $TUI_ENABLED -ne 1 ]]; then
		log "$title"
		if "${cmd[@]}" 2>&1 | tee -a "$UI_LOG" >&2; then
			rc=0
		else
			rc=$?
		fi
		return "$rc"
	fi

	log "$title"
	printf '\n' >&2
	if "${cmd[@]}" 2>&1 | tee -a "$UI_LOG" | tr '\r' '\n' |
		while IFS= read -r line; do
			if [[ $line =~ Package[s]?\ \(([0-9]+)\) ]]; then
				total=${BASH_REMATCH[1]}
			elif [[ $line =~ ^installing\ (.+)\.\.\.$ ]]; then
				done=$((done + 1))
				detail=${BASH_REMATCH[1]}
			fi

			if ((total > 0)); then
				((done > total)) && done=$total
				pct=$((done * 100 / total))
				filled=$((done * width / total))
				((filled > width)) && filled=$width
				fill=$(printf '%*s' "$filled" '' | tr ' ' '#')
				empty=$(printf '%*s' "$((width - filled))" '' | tr ' ' '-')
				printf '\r\033[2K  [%s] %3d%%  %s (%d/%d) %s' \
					"$fill$empty" "$pct" "$title" "$done" "$total" "${detail:-}"
			else
				printf '\r\033[2K  %s %s' \
					"${UI_SPINNER_FRAMES[i % 4]}" "${line:0:100}"
				i=$((i + 1))
			fi
		done; then
		rc=0
	else
		rc=$?
	fi
	printf '\r\033[2K' >&2
	if ((rc != 0)); then
		printf '  [failed] %s\n\n' "$title" >&2
		tail -n 30 "$UI_LOG" >&2 || true
	else
		printf '  [ok] %s\n' "$title" >&2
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
