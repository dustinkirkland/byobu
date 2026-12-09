#    byobu's OSC 133 shell integration -- semantic prompt markers
#    Copyright (C) 2026 Dustin Kirkland
#
#    Authors: Dustin Kirkland <kirkland@byobu.org>
#
#    This program is free software: you can redistribute it and/or modify
#    it under the terms of the GNU General Public License as published by
#    the Free Software Foundation, version 3 of the License.
#
#    This program is distributed in the hope that it will be useful,
#    but WITHOUT ANY WARRANTY; without even the implied warranty of
#    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
#    GNU General Public License for more details.
#
#    You should have received a copy of the GNU General Public License
#    along with this program.  If not, see <http://www.gnu.org/licenses/>.

# Emits OSC 133 semantic-prompt markers -- the protocol iTerm2, Kitty,
# Ghostty, VS Code, and Warp use for jump-to-prompt navigation and
# command-output selection -- so any terminal or tool with OSC 133 support,
# including Trustmux's daemon, can locate prompts and command boundaries
# precisely instead of guessing from rendered text.
#
# Reference: https://gitlab.freedesktop.org/terminal-wg/specifications/-/blob/master/proposals/semantic-prompts.md
#
#   A            -- prompt start
#   B            -- prompt end / command input starts
#   C            -- command executed, output starts
#   D;exit_code  -- command finished
#
# Chains with any existing PROMPT_COMMAND/PS0/PS1 rather than replacing them
# -- this is meant to layer onto a user's own prompt setup (or byobu's own
# colorized one from byobu-enable-prompt), not take it over.
#
# Also aliases `ls` to emit OSC 8 hyperlinks (see the block at the end of
# this file) -- coupled to this same toggle for now, since Trustmux's PWA
# renders OSC 8 links as clickable regardless of where they came from, and
# there's no separate opt-in for shell-side hyperlink emission yet.

# Commands report what they're doing as coding agents do, for byobu's window
# list and Trustmux (byobu-agent-state(1)): while one runs, its pane is
# working (the turning mark); one that ran $BYOBU_LONG_COMMAND seconds (10)
# or more ends done, or failed on a non-zero exit, until you look at its
# window; a shorter one, or one you interrupted, leaves nothing behind. One
# tmux command as a command starts and one as it ends, and tmux itself does
# the sums: no other process, but byobu-agent-state, in the background,
# after a long one. What you sit inside of -- an editor, a pager, ssh, top,
# a coding agent with its own hooks -- isn't work in progress, and is left
# out: $BYOBU_INTERACTIVE_COMMANDS, the commands (first words) to leave out.
__byobu_interactive="vi vim nvim view emacs nano micro hx less more most man info ssh mosh telnet top htop btop atop watch tmux byobu screen claude codex gemini aider python python3 ipython bpython node irb psql mysql sqlite3 redis-cli mongosh"

# A command you sit inside of: you're here, so the last command's done or
# failed (the shell's own, not an agent's) has been seen
__byobu_agent_clear() {
	local p=$TMUX_PANE
	tmux if-shell -F -t "$p" "#{==:#{@agent},shell}" \
		"set -pu -t $p @agent ; set -pu -t $p @agent_state ; set -pu -t $p @agent_since ; set -pu -t $p @agent_detail" \
		>/dev/null 2>&1
}

# $1: the command line
__byobu_agent_start() {
	[ -n "$TMUX_PANE" ] || return 0
	local now cmd=$1 w words first=1
	read -ra words <<< "$cmd"    # split, but never globbed
	# the first word of each command on the line ("make | less" too)
	for w in "${words[@]}"; do
		case "$w" in "|"|"||"|"&&"|";"|"&"|"|&") first=1; continue ;; esac
		[ -n "$first" ] || continue
		case "$w" in *=*|sudo|doas|exec|time|nice|command|builtin|env) continue ;; esac
		case " ${BYOBU_INTERACTIVE_COMMANDS-$__byobu_interactive} " in *" ${w##*/} "*) __byobu_agent_clear; return 0 ;; esac
		first=
	done
	printf -v now '%(%s)T' -1
	cmd=${cmd//[$'\001'-$'\037'$'\177']/ }
	cmd=${cmd:0:80}
	while [ "${cmd%;}" != "$cmd" ]; do cmd=${cmd%;}; done    # tmux's separator
	tmux set -p -t "$TMUX_PANE" @agent shell \; set -p -t "$TMUX_PANE" @agent_state working \; \
		set -p -t "$TMUX_PANE" @agent_since "$now" \; set -pu -t "$TMUX_PANE" @agent_cmd \; \
		set -p -t "$TMUX_PANE" @agent_detail "${cmd:-command}" \; set -pu -t "$TMUX_PANE" @agent_waiting \; \
		if-shell -F "#{||:#{==:#{@byobu_watch},},#{&&:#{!=:#{@byobu_watch},off},#{e|>:#{e|-:$now,#{@byobu_watch_at}},10}}}" \
			"run-shell -b 'byobu-agent-state --watch'" >/dev/null 2>&1
}

# $1: the command's exit status
__byobu_agent_end() {
	[ -n "$TMUX_PANE" ] || return 0
	local now st=done long=${BYOBU_LONG_COMMAND:-10} p=$TMUX_PANE
	printf -v now '%(%s)T' -1
	[ "$1" = 0 ] || st=failed
	[ "$1" = 130 ] && st=x    # interrupted (Ctrl-C): you're right there
	case "$long" in ''|*[!0-9]*) long=10 ;; esac
	tmux if-shell -F -t "$p" "#{&&:#{==:#{@agent},shell},#{||:#{==:#{@agent_state},working},#{==:#{@agent_state},blocked}}}" \
		"if-shell -F -t $p '#{&&:#{!=:$st,x},#{e|>=:#{e|-:$now,#{@agent_since}},$long}}' \
			\"run-shell -b 'byobu-agent-state --pane $p --agent shell $st'\" \
			\"set -pu -t $p @agent ; set -pu -t $p @agent_state ; set -pu -t $p @agent_since ; set -pu -t $p @agent_detail ; set -pu -t $p @agent_waiting\"" \
		>/dev/null 2>&1
}

__byobu_osc133_precmd() {
	# Must be the very first statement: subshells later in this function
	# (or in whatever PROMPT_COMMAND was chained after it) would otherwise
	# clobber $? before we capture the real command's exit status.
	local _exit=$?
	__byobu_agent_end "$_exit"
	# BEL (\a), not ST (ESC \\), terminates these: ST's second byte is a
	# literal backslash, which collides with bash's own \[ \] PS1 parser
	# when the B marker (below) sits inside PS1 -- \\ right before the
	# closing \] reads as an escaped backslash, leaving a stray literal
	# ] in the rendered prompt. BEL is single-byte and OSC-spec-legal.
	printf '\033]133;D;%d\a' "$_exit"
	printf '\033]133;A\a'
	# Hand the command's status on: whatever runs next (the rest of
	# PROMPT_COMMAND, a prompt showing $?, as byobu's own does) must see the
	# command's, not ours
	return "$_exit"
}

__byobu_osc133_preexec() {
	printf '\033]133;C\a'
	# PS0 runs this in a subshell, with the command line already history's
	# last; HISTCONTROL=ignorespace can leave it out, so it's only a label
	local h
	h=$(HISTTIMEFORMAT= builtin history 1)
	[[ $h =~ ^[[:space:]]*[0-9]+\*?[[:space:]]+(.*)$ ]] && h=${BASH_REMATCH[1]}
	__byobu_agent_start "$h"
}

case "$PROMPT_COMMAND" in
	*__byobu_osc133_precmd*) ;;
	"") PROMPT_COMMAND="__byobu_osc133_precmd" ;;
	*)  PROMPT_COMMAND="__byobu_osc133_precmd; ${PROMPT_COMMAND}" ;;
esac

case "$PS0" in
	*__byobu_osc133_preexec*) ;;
	*) PS0="\$(__byobu_osc133_preexec)${PS0}" ;;
esac

__byobu_osc133_b=$'\033]133;B\a'
case "$PS1" in
	*"$__byobu_osc133_b"*) ;;
	*) PS1="${PS1}\[${__byobu_osc133_b}\]" ;;
esac
unset __byobu_osc133_b

# Hyperlink-aware `ls` (OSC 8 links Trustmux, and any other OSC-8-aware
# terminal, render as clickable) -- coupled to shell integration for now:
# the same enable/disable toggle turns both on or off together, since
# there's no separate opt-in for this yet. Two guards:
#   - only if `ls` isn't already aliased -- an existing alias is the
#     user's own choice, not ours to silently override or guess how to
#     merge with;
#   - only if this `ls` actually understands --hyperlink (GNU coreutils
#     >= 9.4, Nov 2023). BSD/macOS ls and older coreutils don't, and
#     unlike a shell ignoring an unset variable, a getopt_long-based tool
#     errors out on a flag it doesn't recognize -- so this must be probed
#     before aliasing, not assumed from the OS or version alone.
if ! alias ls >/dev/null 2>&1 && ls --hyperlink=auto . >/dev/null 2>&1; then
	alias ls='ls --color=auto --hyperlink=auto'
fi

# vi: syntax=sh ts=4 noexpandtab
