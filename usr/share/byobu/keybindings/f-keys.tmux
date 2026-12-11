###############################################################################
#    byobu's tmux f-key keybindings
#
#    Copyright (C) 2011-2024 Dustin Kirkland <kirkland@byobu.org>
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
###############################################################################

# Add F12 to the prefix list
set -g prefix F12

# Clear the slate
source $BYOBU_PREFIX/share/byobu/keybindings/f-keys.tmux.disable

# Byobu's Keybindings
# Documented in: $BYOBU_PREFIX/share/doc/byobu/help.tmux.txt
bind-key -n F1 new-window -n help "sh -c 'LESS=\"\" $BYOBU_PAGER $BYOBU_PREFIX/share/doc/byobu/help.tmux.txt'"
bind-key -n S-F1 new-window -n help "sh -c 'LESS=\"\" $BYOBU_PAGER $BYOBU_PREFIX/share/doc/byobu/help.tmux.txt'"
bind-key -n F2 new-window -c "#{pane_current_path}"
# display-panes flashes the pane numbers first; not on tmux 3.8+, where it's a
# preview of the whole window instead (@byobu_no_display_panes, set by
# byobu-status-tmux; GH #184)
bind-key -n C-F2 if-shell -F "#{@byobu_no_display_panes}" 'split-window -h -c "#{pane_current_path}"' 'display-panes ; split-window -h -c "#{pane_current_path}"'
bind-key -n S-F2 if-shell -F "#{@byobu_no_display_panes}" 'split-window -v -c "#{pane_current_path}"' 'display-panes ; split-window -v -c "#{pane_current_path}"'
bind-key -n C-S-F2 new-session
bind-key -n F3 previous-window
bind-key -n F4 next-window
bind-key -n M-Left previous-window
bind-key -n M-Right next-window
bind-key -n M-Up switch-client -p
bind-key -n M-Down switch-client -n
bind-key -n S-F3 if-shell -F "#{@byobu_no_display_panes}" 'select-pane -t :.-' 'display-panes ; select-pane -t :.-'
bind-key -n S-F4 if-shell -F "#{@byobu_no_display_panes}" 'select-pane -t :.+' 'display-panes ; select-pane -t :.+'
bind-key -n S-Up if-shell -F "#{@byobu_no_display_panes}" 'select-pane -U' 'display-panes ; select-pane -U'
bind-key -n S-Down if-shell -F "#{@byobu_no_display_panes}" 'select-pane -D' 'display-panes ; select-pane -D'
bind-key -n S-Left if-shell -F "#{@byobu_no_display_panes}" 'select-pane -L' 'display-panes ; select-pane -L'
bind-key -n S-Right if-shell -F "#{@byobu_no_display_panes}" 'select-pane -R' 'display-panes ; select-pane -R'
bind-key -n C-F3 if-shell -F "#{@byobu_no_display_panes}" 'swap-pane -s :. -t :.- ; select-pane -t :.-' 'display-panes ; swap-pane -s :. -t :.- ; select-pane -t :.-'
bind-key -n C-F4 if-shell -F "#{@byobu_no_display_panes}" 'swap-pane -s :. -t :.+ ; select-pane -t :.+' 'display-panes ; swap-pane -s :. -t :.+ ; select-pane -t :.+'
bind-key -n C-S-F3 swap-window -t :-1 -d
bind-key -n C-S-F4 swap-window -t :+1 -d
bind-key -n M-S-Up resize-pane -U
bind-key -n M-S-Down resize-pane -D
bind-key -n M-S-Left resize-pane -L
bind-key -n M-S-Right resize-pane -R
bind-key -n F5 source $BYOBU_PREFIX/share/byobu/profiles/tmuxrc
bind-key -n M-F5 run-shell '$BYOBU_PREFIX/lib/byobu/include/toggle-utf8' \; source $BYOBU_PREFIX/share/byobu/profiles/tmuxrc
bind-key -n S-F5 new-window "$BYOBU_PREFIX/lib/byobu/include/cycle-status" \; source $BYOBU_PREFIX/share/byobu/profiles/tmuxrc
bind-key -n C-F5 send-keys ". $BYOBU_PREFIX/bin/byobu-reconnect-sockets" \; send-keys Enter
bind-key -n C-S-F5 new-window -d "byobu-select-profile -r"
bind-key -n F6 detach
bind-key -n M-F6 run-shell '$BYOBU_PREFIX/lib/byobu/include/tmux-detach-all-but-current-client'
bind-key -n S-F6 run-shell 'exec touch $BYOBU_RUN_DIR/no-logout' \; detach
bind-key -n C-F6 kill-pane
bind-key -n F7 copy-mode
bind-key -n S-F7 capture-pane -S -32768 \; save-buffer "$BYOBU_RUN_DIR/printscreen" \; delete-buffer \; new-window -n "PRINTSCREEN" "$BYOBU_EDITOR $BYOBU_RUN_DIR/printscreen"
bind-key -n M-NPage copy-mode \; send-keys NPage
bind-key -n M-PPage copy-mode \; send-keys PPage
bind-key -n F8 command-prompt -p "(rename-window) " "rename-window \"%%\""
bind-key -n C-F8 command-prompt -p "(rename-session) " "rename-session \"%%\""
bind-key -n S-F8 next-layout
bind-key -n M-S-F8 new-window "byobu-layout restore; clear; $SHELL"
bind-key -n C-S-F8 command-prompt -p "Save byobu layout as:" "set-buffer \"%%\" ; run-shell \"byobu-layout save\""
bind-key -n F9 new-window -n config byobu-config
bind-key -n S-F9 command-prompt -p "Send command to all panes:" "set-buffer \"%%\" ; run-shell \"$BYOBU_PREFIX/lib/byobu/include/tmux-send-command-to-all-panes\""
bind-key -n C-F9 command-prompt -p "Send command to all windows:" "set-buffer \"%%\" ; run-shell \"$BYOBU_PREFIX/lib/byobu/include/tmux-send-command-to-all-windows\""
bind-key -n M-F9 if-shell -F "#{@byobu_no_display_panes}" 'setw synchronize-panes' 'display-panes ; setw synchronize-panes'
bind-key -n M-F11 break-pane
bind-key -n C-F11 join-pane -h -s :. -t :-1
bind-key -n S-F11 resize-pane -Z
bind-key -n S-F12 source $BYOBU_PREFIX/share/byobu/keybindings/f-keys.tmux.disable \; display-message "Byobu F-keys: DISABLED"
bind-key -n C-S-F12 new-window $BYOBU_PREFIX/lib/byobu/include/mondrian
# Alt-F12 toggles tmux's mouse from whatever it is now (on: off, off: on)
bind-key -n M-F12 if-shell -F "#{mouse}" "source $BYOBU_PREFIX/share/byobu/keybindings/mouse.tmux.disable" "source $BYOBU_PREFIX/share/byobu/keybindings/mouse.tmux.enable"
bind-key -n M-IC paste-buffer

# F12 then an F-key sends that F-key to the application (eg. Midnight
# Commander) instead of running byobu's binding. LP: #1814466
bind-key F1 send-keys F1
bind-key F2 send-keys F2
bind-key F3 send-keys F3
bind-key F4 send-keys F4
bind-key F5 send-keys F5
bind-key F6 send-keys F6
bind-key F7 send-keys F7
bind-key F8 send-keys F8
bind-key F9 send-keys F9
bind-key F10 send-keys F10
bind-key F11 send-keys F11
bind-key F12 send-keys F12

bind-key -n C-a new-window -n "ctrl-a" "byobu-ctrl-a"
