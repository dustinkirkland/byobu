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

# zsh counterpart to shell-integration.bash -- see that file for the OSC 133
# marker reference and rationale, and for the hyperlink-aware `ls` alias
# rationale (coupled to this same toggle for now). zsh's native
# precmd/preexec hook arrays make this simpler than bash's
# PROMPT_COMMAND/PS0 juggling: no risk of reordering someone else's chained
# PROMPT_COMMAND string, just an array entry each, and $? is still the last
# command's exit status when a precmd function runs, same as bash.

# Commands report what they're doing as coding agents do -- see
# shell-integration.bash for what and why; the same two tmux commands.
zmodload -F zsh/datetime p:EPOCHSECONDS 2>/dev/null

__byobu_interactive="vi vim nvim view emacs nano micro hx less more most man info ssh mosh telnet top htop btop atop watch tmux byobu screen claude codex gemini aider python python3 ipython bpython node irb psql mysql sqlite3 redis-cli mongosh"

# A command you sit inside of: you're here, so the last command's done or
# failed (the shell's own, not an agent's) has been seen
__byobu_agent_clear() {
	local p=$TMUX_PANE
	tmux if-shell -F -t "$p" "#{==:#{@agent},shell}" \
		"set -pu -t $p @agent ; set -pu -t $p @agent_state ; set -pu -t $p @agent_since ; set -pu -t $p @agent_detail" \
		>/dev/null 2>&1
}

# $1: the command line (preexec's own first argument)
__byobu_agent_start() {
	[[ -n "$TMUX_PANE" ]] || return 0
	local w first=1
	# the first word of each command on the line ("make | less" too)
	for w in ${=1}; do
		case "$w" in "|"|"||"|"&&"|";"|"&"|"|&") first=1; continue ;; esac
		[[ -n "$first" ]] || continue
		case "$w" in *=*|sudo|doas|exec|time|nice|command|builtin|env) continue ;; esac
		case " ${BYOBU_INTERACTIVE_COMMANDS-$__byobu_interactive} " in *" ${w:t} "*) __byobu_agent_clear; return 0 ;; esac
		first=
	done
	local cmd=${1//[[:cntrl:]]/ }
	cmd=${cmd[1,80]}
	while [[ "$cmd" == *";" ]]; do cmd=${cmd%;}; done    # tmux's separator
	tmux set -p -t "$TMUX_PANE" @agent shell \; set -p -t "$TMUX_PANE" @agent_state working \; \
		set -p -t "$TMUX_PANE" @agent_since "${EPOCHSECONDS:-$(date +%s)}" \; set -pu -t "$TMUX_PANE" @agent_cmd \; \
		set -p -t "$TMUX_PANE" @agent_detail "${cmd:-command}" \; set -pu -t "$TMUX_PANE" @agent_waiting \; \
		if-shell -F "#{||:#{==:#{@byobu_watch},},#{&&:#{!=:#{@byobu_watch},off},#{e|>:#{e|-:${EPOCHSECONDS:-$(date +%s)},#{@byobu_watch_at}},10}}}" \
			"run-shell -b 'byobu-agent-state --watch'" >/dev/null 2>&1
}

# $1: the command's exit status
__byobu_agent_end() {
	[[ -n "$TMUX_PANE" ]] || return 0
	local now=${EPOCHSECONDS:-$(date +%s)} st=done long=${BYOBU_LONG_COMMAND:-10} p=$TMUX_PANE
	[[ "$1" == 0 ]] || st=failed
	[[ "$1" == 130 ]] && st=x    # interrupted (Ctrl-C): you're right there
	[[ "$long" == <-> ]] || long=10
	tmux if-shell -F -t "$p" "#{&&:#{==:#{@agent},shell},#{||:#{==:#{@agent_state},working},#{==:#{@agent_state},blocked}}}" \
		"if-shell -F -t $p '#{&&:#{!=:$st,x},#{e|>=:#{e|-:$now,#{@agent_since}},$long}}' \
			\"run-shell -b 'byobu-agent-state --pane $p --agent shell $st'\" \
			\"set -pu -t $p @agent ; set -pu -t $p @agent_state ; set -pu -t $p @agent_since ; set -pu -t $p @agent_detail ; set -pu -t $p @agent_waiting\"" \
		>/dev/null 2>&1
}

__byobu_osc133_precmd() {
	local _exit=$?
	__byobu_agent_end "$_exit"
	# BEL (\a), not ST (ESC \\) -- see shell-integration.bash for why: ST's
	# second byte is a literal backslash, which can collide with a prompt
	# framework's own escaping when the B marker sits inside $PROMPT. BEL
	# is single-byte and OSC-spec-legal; using it uniformly here too.
	printf '\033]133;D;%d\a' "$_exit"
	printf '\033]133;A\a'
	# Hand the command's status on: whatever runs next (the rest of
	# PROMPT_COMMAND, a prompt showing $?, as byobu's own does) must see the
	# command's, not ours
	return "$_exit"
}

__byobu_osc133_preexec() {
	printf '\033]133;C\a'
	__byobu_agent_start "$1"
}

if [[ -z "${precmd_functions[(r)__byobu_osc133_precmd]}" ]]; then
	precmd_functions=(__byobu_osc133_precmd $precmd_functions)
fi
if [[ -z "${preexec_functions[(r)__byobu_osc133_preexec]}" ]]; then
	preexec_functions=(__byobu_osc133_preexec $preexec_functions)
fi

__byobu_osc133_b=$'\033]133;B\a'
case "$PROMPT" in
	*"$__byobu_osc133_b"*) ;;
	*) PROMPT="${PROMPT}%{${__byobu_osc133_b}%}" ;;
esac
unset __byobu_osc133_b

# Hyperlink-aware `ls` -- see shell-integration.bash for the full rationale.
if ! alias ls >/dev/null 2>&1 && ls --hyperlink=auto . >/dev/null 2>&1; then
	alias ls='ls --color=auto --hyperlink=auto'
fi

# vi: syntax=sh ts=4 noexpandtab
