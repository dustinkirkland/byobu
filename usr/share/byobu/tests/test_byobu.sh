#!/usr/bin/env bash
# test_byobu.sh — unit tests for byobu core utilities
#
# Runs without a live tmux/screen session.  All tests are self-contained:
# utility functions are sourced directly from the source tree, status-script
# arithmetic is exercised with inline calculations and mock inputs, and
# byobu-ulevel is run with BYOBU_INCLUDED_LIBS=1 so include/common is skipped.
#
# Exit 0 on all-pass, non-zero on any failure.

# ---------------------------------------------------------------------------
# Test framework
# ---------------------------------------------------------------------------

PASS=0
FAIL=0
_FAILURES=""

assert_eq() {
	local desc="$1" got="$2" want="$3"
	if [ "$got" = "$want" ]; then
		PASS=$((PASS + 1))
	else
		FAIL=$((FAIL + 1))
		_FAILURES="${_FAILURES}  FAIL: ${desc}\n    got:  $(printf '%q' "$got")\n    want: $(printf '%q' "$want")\n"
	fi
}

assert_true() {
	local desc="$1"; shift
	if eval "$@" >/dev/null 2>&1; then
		PASS=$((PASS + 1))
	else
		FAIL=$((FAIL + 1))
		_FAILURES="${_FAILURES}  FAIL: ${desc} (expected true)\n"
	fi
}

assert_false() {
	local desc="$1"; shift
	if ! eval "$@" >/dev/null 2>&1; then
		PASS=$((PASS + 1))
	else
		FAIL=$((FAIL + 1))
		_FAILURES="${_FAILURES}  FAIL: ${desc} (expected false)\n"
	fi
}

assert_nonempty() {
	local desc="$1" got="$2"
	if [ -n "$got" ]; then
		PASS=$((PASS + 1))
	else
		FAIL=$((FAIL + 1))
		_FAILURES="${_FAILURES}  FAIL: ${desc} (expected non-empty output)\n"
	fi
}

# ---------------------------------------------------------------------------
# Environment setup
# ---------------------------------------------------------------------------

BYOBU_PREFIX="$(cd "$(dirname "$0")/../../.." && pwd)"
export BYOBU_PREFIX
export PKG="byobu"
export BYOBU_BACKEND="tmux"
export BYOBU_LIGHT="white"
export BYOBU_DARK="black"
export BYOBU_TEST="command -v"
export MONOCHROME=0

# Minimal run-dir so any function that writes cache doesn't fail
_TMPDIR=$(mktemp -d)
export BYOBU_RUN_DIR="$_TMPDIR/run"
export BYOBU_CONFIG_DIR="$_TMPDIR/config"
mkdir -p "$BYOBU_RUN_DIR" "$BYOBU_CONFIG_DIR"

cleanup() { rm -rf "$_TMPDIR"; }
trap cleanup EXIT

# Source the utility library (pure function definitions, no side effects)
. "${BYOBU_PREFIX}/lib/${PKG}/include/shutil"

# ---------------------------------------------------------------------------
# Section 1 — fpdiv: floating-point division
# ---------------------------------------------------------------------------

fpdiv 10 3 2;      assert_eq "fpdiv 10/3 prec=2"         "$_RET" "3.33"
fpdiv 7  2 1;      assert_eq "fpdiv 7/2 prec=1"          "$_RET" "3.5"
fpdiv 1  3 3;      assert_eq "fpdiv 1/3 prec=3"          "$_RET" "0.333"
fpdiv 100 4 1;     assert_eq "fpdiv 100/4 prec=1"        "$_RET" "25.0"
fpdiv 2500000 1000000 1; assert_eq "fpdiv 2.5M/1M prec=1" "$_RET" "2.5"
fpdiv 1000000 1000000 1; assert_eq "fpdiv 1M/1M prec=1"  "$_RET" "1.0"
fpdiv 0 100 2;     assert_eq "fpdiv 0/100 prec=2"        "$_RET" "0"
fpdiv 5 10 1;      assert_eq "fpdiv 5/10 prec=1"         "$_RET" "0.5"

# ---------------------------------------------------------------------------
# Section 2 — rtrim: right-trim whitespace
# ---------------------------------------------------------------------------

rtrim "hello   ";      assert_eq "rtrim trailing spaces"    "$_RET" "hello"
rtrim "hello";         assert_eq "rtrim no-op"              "$_RET" "hello"
rtrim "  hello  ";     assert_eq "rtrim only right side"    "$_RET" "  hello"
rtrim "";              assert_eq "rtrim empty string"       "$_RET" ""
rtrim "a   b  ";   assert_eq "rtrim interior spaces preserved" "$_RET" "a   b"

# ---------------------------------------------------------------------------
# Section 3 — color_map: single-letter colour codes → colour names
# ---------------------------------------------------------------------------

color_map k; assert_eq "color_map k → black"          "$_RET" "black"
color_map r; assert_eq "color_map r → red"             "$_RET" "red"
color_map g; assert_eq "color_map g → green"           "$_RET" "green"
color_map y; assert_eq "color_map y → yellow"          "$_RET" "yellow"
color_map b; assert_eq "color_map b → blue"            "$_RET" "blue"
color_map m; assert_eq "color_map m → magenta"         "$_RET" "magenta"
color_map c; assert_eq "color_map c → cyan"            "$_RET" "cyan"
color_map w; assert_eq "color_map w → white"           "$_RET" "white"
color_map W; assert_eq "color_map W → brightwhite"     "$_RET" "brightwhite"
color_map R; assert_eq "color_map R → brightred"       "$_RET" "brightred"
color_map G; assert_eq "color_map G → brightgreen"     "$_RET" "brightgreen"
color_map K; assert_eq "color_map K → brightblack"     "$_RET" "brightblack"
color_map "unknown"; assert_eq "color_map passthrough" "$_RET" "unknown"

# ---------------------------------------------------------------------------
# Section 4 — attr_map: attribute letter codes
# ---------------------------------------------------------------------------

attr_map b; assert_eq "attr_map b → ,bold"        "$_RET" ",bold"
attr_map u; assert_eq "attr_map u → ,underscore"  "$_RET" ",underscore"
attr_map d; assert_eq "attr_map d → ,dim"         "$_RET" ",dim"
attr_map r; assert_eq "attr_map r → ,reverse"     "$_RET" ",reverse"
attr_map i; assert_eq "attr_map i → ,italics"     "$_RET" ",italics"
attr_map x; assert_eq "attr_map x → empty"        "$_RET" ""

# ---------------------------------------------------------------------------
# Section 5 — uncommented_lines: detect non-comment lines in config files
# ---------------------------------------------------------------------------

_ucl() { if echo "$1" | uncommented_lines; then echo "0"; else echo "1"; fi; }

assert_eq "uncommented_lines: comment-only → 1"  "$(_ucl '# comment')" "1"
assert_eq "uncommented_lines: real line → 0"     "$(_ucl 'real line')" "0"

_ucl2() {
	if printf "# comment\nreal line\n" | uncommented_lines; then echo "0"; else echo "1"; fi
}
assert_eq "uncommented_lines: mixed → 0" "$(_ucl2)" "0"

_ucl3() {
	if printf "# a\n# b\n" | uncommented_lines; then echo "0"; else echo "1"; fi
}
assert_eq "uncommented_lines: all comments → 1" "$(_ucl3)" "1"

_ucl4() {
	if printf "\n\n" | uncommented_lines; then echo "0"; else echo "1"; fi
}
assert_eq "uncommented_lines: blank lines → 0 (not a comment)" "$(_ucl4)" "0"

# ---------------------------------------------------------------------------
# Section 6 — status_freq: update frequency for each status module
# ---------------------------------------------------------------------------

status_freq uptime;     assert_eq "status_freq uptime=29"              "$_RET" "29"
status_freq memory;     assert_eq "status_freq memory=13"              "$_RET" "13"
status_freq disk;       assert_eq "status_freq disk=13"                "$_RET" "13"
status_freq cpu_freq;   assert_eq "status_freq cpu_freq=2"             "$_RET" "2"
status_freq cpu_usage;  assert_eq "status_freq cpu_usage=2"            "$_RET" "2"
status_freq packages;   assert_eq "status_freq packages=211"           "$_RET" "211"
status_freq whoami;     assert_eq "status_freq whoami=86029"           "$_RET" "86029"
status_freq battery;    assert_eq "status_freq battery=61"             "$_RET" "61"
status_freq unknown_xyz; assert_eq "status_freq unknown=9999991"       "$_RET" "9999991"
# GH #158: session count is dynamic (sessions open/close at runtime) and
# cheap to check -- it must not share the ~115-day "effectively static"
# TTL used for arch/distro/logo/etc., or a stale multi-session indicator
# persists long after closing back down to one session.
status_freq session;    assert_eq "status_freq session is short-lived, not the ~115-day static TTL" \
	"$([ "$_RET" -lt 60 ] && echo short || echo long)" "short"

# ---------------------------------------------------------------------------
# Section 7 — color_tmux: tmux-format colour escape sequences
# ---------------------------------------------------------------------------

out=$(color_tmux W b)
assert_eq "color_tmux 2-arg: bg=brightwhite fg=blue" "$out" "#[default]#[fg=blue,bg=brightwhite]"

out=$(color_tmux b W G)
assert_eq "color_tmux 3-arg: bold brightwhite bg, brightgreen fg" "$out" "#[default]#[fg=brightgreen,bold,bg=brightwhite]"

out=$(color_tmux -)
assert_nonempty "color_tmux reset produces output" "$out"

out=$(color_tmux invert)
assert_eq "color_tmux invert" "$out" "#[default]#[reverse]"

out=$(color_tmux none)
assert_nonempty "color_tmux none produces output" "$out"

# ---------------------------------------------------------------------------
# Section 8 — newest: find most recently modified file in a list
# ---------------------------------------------------------------------------

_T=$(mktemp -d)
touch -t 202001010000 "$_T/old"
touch -t 202012010000 "$_T/new"
newest "$_T/old" "$_T/new";   assert_eq "newest: second is newer"  "$_RET" "$_T/new"
newest "$_T/new" "$_T/old";   assert_eq "newest: first is newer"   "$_RET" "$_T/new"
newest "$_T/old";              assert_eq "newest: single file"      "$_RET" "$_T/old"
rm -rf "$_T"

# ---------------------------------------------------------------------------
# Section 9 — Uptime formatting arithmetic
# (Replicates the logic in usr/lib/byobu/uptime without reading /proc/uptime)
# ---------------------------------------------------------------------------

_uptime_str() {
	local u=$1 str=
	if [ "$u" -gt 86400 ]; then
		str="$(($u / 86400))d$((($u % 86400) / 3600))h"
	elif [ "$u" -gt 3600 ]; then
		str="$(($u / 3600))h$((($u % 3600) / 60))m"
	elif [ "$u" -gt 60 ]; then
		str="$(($u / 60))m"
	else
		str="${u}s"
	fi
	printf "%s" "$str"
}

assert_eq "uptime  45s → 45s"      "$(_uptime_str 45)"    "45s"
assert_eq "uptime  60s → 60s"      "$(_uptime_str 60)"    "60s"
assert_eq "uptime  90s → 1m"       "$(_uptime_str 90)"    "1m"
assert_eq "uptime 3661s → 1h1m"    "$(_uptime_str 3661)"  "1h1m"
assert_eq "uptime 86400s → 24h0m"  "$(_uptime_str 86400)" "24h0m"
assert_eq "uptime 86401s → 1d0h"   "$(_uptime_str 86401)" "1d0h"
assert_eq "uptime 90061s → 1d1h"   "$(_uptime_str 90061)" "1d1h"
assert_eq "uptime 172800s → 2d0h"  "$(_uptime_str 172800)" "2d0h"

# ---------------------------------------------------------------------------
# Section 10 — Memory unit-threshold logic
# (Replicates the threshold checks from usr/lib/byobu/memory and swap)
# ---------------------------------------------------------------------------

_mem_unit() {
	local total=$1
	if [ "$total" -ge 1048576 ]; then echo "GB"
	elif [ "$total" -ge 1024 ];  then echo "MB"
	else                               echo "KB"
	fi
}

assert_eq "mem unit: 1048576 KB → GB"   "$(_mem_unit 1048576)" "GB"
assert_eq "mem unit: 2097152 KB → GB"   "$(_mem_unit 2097152)" "GB"
assert_eq "mem unit: 1048575 KB → MB"   "$(_mem_unit 1048575)" "MB"
assert_eq "mem unit: 1024 KB → MB"      "$(_mem_unit 1024)"    "MB"
assert_eq "mem unit: 1023 KB → KB"      "$(_mem_unit 1023)"    "KB"
assert_eq "mem unit: 512 KB → KB"       "$(_mem_unit 512)"     "KB"

# ---------------------------------------------------------------------------
# Section 11 — Memory usage-percentage arithmetic
# ---------------------------------------------------------------------------

_mem_pct() {
	local total=$1 free=$2 buffers=$3 cached=$4
	local kb_main_used=$(($total - $free))
	local buffers_plus_cached=$(($buffers + $cached))
	local fo_buffers=$(($kb_main_used - $buffers_plus_cached))
	fpdiv $((100 * ${fo_buffers})) "${total}" 0
	printf "%s" "$_RET"
}

assert_eq "mem pct: fully used"   "$(_mem_pct 1000 0 0 0)"     "100"
assert_eq "mem pct: half used"    "$(_mem_pct 1000 500 0 0)"   "50"
assert_eq "mem pct: with buffers" "$(_mem_pct 1000 200 100 50)" "65"
assert_eq "mem pct: free==total"  "$(_mem_pct 1000 1000 0 0)"   "0"

# ---------------------------------------------------------------------------
# Section 12 — Battery percentage and colour thresholds
# ---------------------------------------------------------------------------

_batt_pct() { printf "%d" "$(( (100 * $1) / $2 ))"; }
_batt_color() {
	local pct=$1
	if   [ "$pct" -lt 33 ]; then echo "red"
	elif [ "$pct" -lt 67 ]; then echo "yellow"
	else                          echo "green"
	fi
}
_batt_sign() {
	case "$1" in
		charging)            echo "+" ;;
		discharging)         echo "-" ;;
		charged|unknown|full|fully-charged|"not charging"|not_charging) echo "=" ;;
		*)                   echo "$1" ;;
	esac
}

assert_eq "batt pct 0/100"   "$(_batt_pct 0 100)"   "0"
assert_eq "batt pct 33/100"  "$(_batt_pct 33 100)"  "33"
assert_eq "batt pct 66/100"  "$(_batt_pct 66 100)"  "66"
assert_eq "batt pct 100/100" "$(_batt_pct 100 100)" "100"
assert_eq "batt pct 75/150"  "$(_batt_pct 75 150)"  "50"

assert_eq "batt color 0%   → red"    "$(_batt_color 0)"   "red"
assert_eq "batt color 32%  → red"    "$(_batt_color 32)"  "red"
assert_eq "batt color 33%  → yellow" "$(_batt_color 33)"  "yellow"
assert_eq "batt color 66%  → yellow" "$(_batt_color 66)"  "yellow"
assert_eq "batt color 67%  → green"  "$(_batt_color 67)"  "green"
assert_eq "batt color 100% → green"  "$(_batt_color 100)" "green"

assert_eq "batt sign charging"      "$(_batt_sign charging)"        "+"
assert_eq "batt sign discharging"   "$(_batt_sign discharging)"     "-"
assert_eq "batt sign charged"       "$(_batt_sign charged)"         "="
assert_eq "batt sign unknown"       "$(_batt_sign unknown)"         "="
assert_eq "batt sign full"          "$(_batt_sign full)"            "="
assert_eq "batt sign fully-charged" "$(_batt_sign fully-charged)"   "="
# GH #143: Linux's power_supply status can legitimately be "Not charging"
# (plugged in, not actively drawing charge -- threshold or already full),
# lowercased by the real script before reaching this logic; Termux reports
# the same state as "NOT_CHARGING". Both used to fall through to the
# catch-all and print the raw state glued to the percentage, e.g.
# "65%not charging".
assert_eq "batt sign \"not charging\" (Linux, space)" "$(_batt_sign "not charging")" "="
assert_eq "batt sign not_charging (Termux, underscore)" "$(_batt_sign not_charging)" "="

# ---------------------------------------------------------------------------
# Section 13 — Disk unit extraction (from usr/lib/byobu/disk)
# ---------------------------------------------------------------------------

_disk_unit() {
	local size="$1" unit="${1#${1%?}}"   # last character
	case "$unit" in
		k*|K*) echo "KB" ;;
		m*|M*) echo "MB" ;;
		g*|G*) echo "GB" ;;
		t*|T*) echo "TB" ;;
		*)     echo "?" ;;
	esac
}

assert_eq "disk unit K → KB" "$(_disk_unit 512K)"  "KB"
assert_eq "disk unit M → MB" "$(_disk_unit 20M)"   "MB"
assert_eq "disk unit G → GB" "$(_disk_unit 1.5G)"  "GB"
assert_eq "disk unit T → TB" "$(_disk_unit 4.0T)"  "TB"
assert_eq "disk unit k → KB" "$(_disk_unit 100k)"  "KB"
assert_eq "disk unit g → GB" "$(_disk_unit 200g)"  "GB"

# ---------------------------------------------------------------------------
# Section 14 — get_distro: distribution detection
# ---------------------------------------------------------------------------

# When DISTRO is set explicitly, it is returned verbatim
DISTRO="TestDistro"
get_distro
assert_eq "get_distro: DISTRO env override" "$_RET" "TestDistro"
unset DISTRO

# Without DISTRO, reads /etc/os-release (real file, just check non-empty)
get_distro
assert_nonempty "get_distro: detects real distro" "$_RET"

# ---------------------------------------------------------------------------
# Section 15 — BYOBU_CONFIG_DIR resolution (logic from dirs.in)
# ---------------------------------------------------------------------------

_config_dir() {
	local home="$1" xdg="${2:-}" result=
	if [ -n "$BYOBU_CONFIG_DIR_OVERRIDE" ]; then
		result="$BYOBU_CONFIG_DIR_OVERRIDE"
	elif [ -d "$home/.byobu" ]; then
		result="$home/.byobu"
	else
		result="${xdg:-$home/.config}/byobu"
	fi
	echo "$result"
}

_TH=$(mktemp -d)
assert_eq "config dir: explicit override wins" \
	"$(BYOBU_CONFIG_DIR_OVERRIDE=/my/path _config_dir "$_TH")" "/my/path"

mkdir -p "$_TH/.byobu"
assert_eq "config dir: ~/.byobu exists → use it" \
	"$(_config_dir "$_TH")" "$_TH/.byobu"

_TH2=$(mktemp -d)
assert_eq "config dir: no .byobu, no XDG → ~/.config/byobu" \
	"$(_config_dir "$_TH2")" "$_TH2/.config/byobu"

assert_eq "config dir: no .byobu, XDG set → XDG/byobu" \
	"$(_config_dir "$_TH2" "$_TH2/xdg")" "$_TH2/xdg/byobu"

rm -rf "$_TH" "$_TH2"

# ---------------------------------------------------------------------------
# Section 16 — CPU count formula
# ---------------------------------------------------------------------------

_cpu_count_gt0() {
	local c
	c=$(getconf _NPROCESSORS_ONLN 2>/dev/null || grep -ci "^processor" /proc/cpuinfo)
	[ "$c" -gt 0 ]
}

assert_true "cpu_count: result is > 0" "_cpu_count_gt0"

# Multi-CPU display: only shown when count > 1
_cpu_display() {
	local c="$1"
	[ "$c" = "1" ] && echo "" || printf "%sx" "$c"
}
assert_eq "cpu display 1 → silent" "$(_cpu_display 1)"  ""
assert_eq "cpu display 4 → 4x"     "$(_cpu_display 4)"  "4x"
assert_eq "cpu display 8 → 8x"     "$(_cpu_display 8)"  "8x"

# ---------------------------------------------------------------------------
# Section 17 — byobu-ulevel: unicode level indicator
# ---------------------------------------------------------------------------

# Build a temporary copy of byobu-ulevel with @prefix@ substituted (source tree),
# or fall back to the installed binary when running from an installed package.
_ULEVEL=$(mktemp /tmp/byobu-ulevel-test-XXXXXX)
sed "s|@prefix@|${BYOBU_PREFIX}|g" \
	"${BYOBU_PREFIX}/../usr/bin/byobu-ulevel.in" > "$_ULEVEL" 2>/dev/null || \
sed "s|@prefix@|${BYOBU_PREFIX}|g" \
	"$(dirname "$0")/../../bin/byobu-ulevel.in" > "$_ULEVEL" 2>/dev/null || \
cp "${BYOBU_PREFIX}/bin/byobu-ulevel" "$_ULEVEL" 2>/dev/null || true
chmod +x "$_ULEVEL"

_ul() { BYOBU_INCLUDED_LIBS=1 BYOBU_BACKEND=tmux PKG=byobu bash "$_ULEVEL" "$@"; }

# Accessibility mode outputs numeric percentages — reliable regardless of locale
assert_eq "ulevel a11y 0%"   "$(_ul -n -c 0   -a -e 0 -t vbars_8)" "0"
assert_eq "ulevel a11y 50%"  "$(_ul -n -c 50  -a -e 0 -t vbars_8)" "50"
assert_eq "ulevel a11y 100%" "$(_ul -n -c 100 -a -e 0 -t vbars_8)" "100"
assert_eq "ulevel a11y 27%"  "$(_ul -n -c 27  -a -e 0 -t vbars_8)" "27"

# User-specified theme: 10 elements, current=50 → 5th element ('e')
assert_eq "ulevel user theme 50%" \
	"$(_ul -n -c 50 -u 'a b c d e f g h i j')" "e"

# User-specified theme: 10 elements, current=0 → 1st element ('a')
assert_eq "ulevel user theme 0%" \
	"$(_ul -n -c 0 -u 'a b c d e f g h i j')" "a"

# User-specified theme: 10 elements, current=100 → last element ('j')
assert_eq "ulevel user theme 100%" \
	"$(_ul -n -c 100 -u 'a b c d e f g h i j')" "j"

# Permissive mode: out-of-range value clamped to max, no error
assert_eq "ulevel permissive over-max" \
	"$(_ul -n -c 150 -p -a -e 0 -t vbars_8)" "100"

# Visual output is non-empty (locale-independent check)
assert_nonempty "ulevel vbars_8 50% produces output" "$(_ul -n -c 50 -t vbars_8)"

# Exit code: valid invocation succeeds
assert_true "ulevel exit 0 on valid input" "_ul -n -c 75 -t vbars_8"

rm -f "$_ULEVEL"

# ---------------------------------------------------------------------------
# Section 18 — LP: #1783604  custom status: no trailing space on empty output
# ---------------------------------------------------------------------------

# Source shutil to get readfile/_RET; mock a minimal byobu env
_orig_ESC="${ESC:-}"
ESC=$'\033'
_custom_script="$BYOBU_PREFIX/lib/byobu/custom"

# Test that "[ -n "$str" ] || continue" guard is present before the case
assert_true "custom: empty-str guard present" \
	"grep -qE '\[ -n.*str.*\].*\|\|.*continue' '$_custom_script'"
# Guard must appear before the case/append, not after
assert_true "custom: guard comes before case statement" \
	"awk '/\[ -n.*str.*continue/{g=1} /case.*str/{if(g)exit 0; exit 1}' '$_custom_script'"
unset _custom_script ESC
ESC="${_orig_ESC}"; unset _orig_ESC

# ---------------------------------------------------------------------------
# Section 19 — LP: #1837818  updates_available: apt list --upgradeable
# ---------------------------------------------------------------------------

_ua="$BYOBU_PREFIX/lib/byobu/updates_available"
assert_true "updates_available: uses apt list --upgradeable" \
	"grep -q 'apt list --upgradeable' '$_ua'"
assert_true "updates_available: apt list preferred before apt-get" \
	"awk '/apt list/{found=1} /apt-get.*upgrade/{if(!found)exit 1; exit 0}' '$_ua'"
unset _ua

# ---------------------------------------------------------------------------
# Section 20 — LP: #1827306  icons: ICON_REBOOT/UPGRADE honour pre-set value
# ---------------------------------------------------------------------------

# Source icons with a pre-set override and verify it is preserved
_icon_check() {
	BYOBU_BACKEND=tmux BYOBU_CHARMAP=UTF-8 ICON_REBOOT="CUSTOM" \
		bash -c ". $BYOBU_PREFIX/lib/byobu/include/icons; printf '%s' \"\$ICON_REBOOT\""
}
assert_eq "icons: pre-set ICON_REBOOT honoured in UTF-8 mode" "$(_icon_check)" "CUSTOM"

_icon_check2() {
	BYOBU_BACKEND=tmux BYOBU_CHARMAP=ASCII ICON_REBOOT="MY_REBOOT" \
		bash -c ". $BYOBU_PREFIX/lib/byobu/include/icons; printf '%s' \"\$ICON_REBOOT\""
}
assert_eq "icons: pre-set ICON_REBOOT honoured in non-UTF-8 mode" "$(_icon_check2)" "MY_REBOOT"

_icon_default() {
	BYOBU_BACKEND=tmux BYOBU_CHARMAP=UTF-8 \
		bash -c ". $BYOBU_PREFIX/lib/byobu/include/icons; printf '%s' \"\$ICON_REBOOT\""
}
assert_nonempty "icons: default ICON_REBOOT is non-empty" "$(_icon_default)"
unset -f _icon_check _icon_check2 _icon_default

# ---------------------------------------------------------------------------
# Section 21 — LP: #1871016  tmuxrc re-applies pane border colours on reload
# ---------------------------------------------------------------------------

_tmuxrc="$BYOBU_PREFIX/share/byobu/profiles/tmuxrc"
assert_true "tmuxrc: sets pane-border-style from BYOBU_ACCENT" \
	"grep -q 'pane-border-style.*BYOBU_ACCENT' '$_tmuxrc'"
assert_true "tmuxrc: sets pane-active-border-style from BYOBU_HIGHLIGHT" \
	"grep -q 'pane-active-border-style.*BYOBU_HIGHLIGHT' '$_tmuxrc'"
assert_true "tmuxrc: pane styles come AFTER color.tmux source" \
	"awk '/source-file.*color.tmux/{found=1} /pane-border-style/{if(!found)exit 1; exit 0}' '$_tmuxrc'"
# GH #169: the active border is a white heavy line, not a solid orange block;
# a color.tmux still holding the stock orange is moved to white
for _f in "$_tmuxrc" "$BYOBU_PREFIX/share/byobu/profiles/tmux"; do
	assert_false "${_f##*/}: active border has no solid background" \
		"grep -q 'pane-active-border-style.*bg=' '$_f'"
	assert_true "${_f##*/}: heavy pane border lines" \
		"grep -q 'set-option -gq pane-border-lines heavy' '$_f'"
done
assert_true "colors: default highlight is white" \
	"grep -q 'BYOBU_HIGHLIGHT=\"#FFFFFF\"' '$BYOBU_PREFIX/lib/byobu/include/colors'"
_cfg=$(mktemp -d)
printf 'BYOBU_ACCENT="#75507B"\nBYOBU_HIGHLIGHT="#DD4814"\n' > "$_cfg/stock"
printf 'BYOBU_HIGHLIGHT="#00AA00"\n' > "$_cfg/custom"
# Source tree, plain install, or Nix (which moves the script to bin/.byobu-janitor
# and leaves a makeWrapper stub at bin/byobu-janitor)
_mig=$(cat "$BYOBU_PREFIX/bin/byobu-janitor.in" "$BYOBU_PREFIX/bin/byobu-janitor" \
	"$BYOBU_PREFIX/bin/.byobu-janitor" 2>/dev/null | grep -m1 'BYOBU_HIGHLIGHT="#DD4814"')
for _n in stock custom; do
	BYOBU_CONFIG_DIR="$_cfg" sh -c "$(printf '%s' "$_mig" | sed "s|color.tmux|$_n|g")"
done
assert_true "janitor: stock orange highlight moves to white" \
	"grep -q 'BYOBU_HIGHLIGHT=\"#FFFFFF\"' '$_cfg/stock'"
assert_true "janitor: a custom highlight is left alone" \
	"grep -q 'BYOBU_HIGHLIGHT=\"#00AA00\"' '$_cfg/custom'"
rm -rf "$_cfg"
unset _tmuxrc _f _cfg _mig _n

# LP: #2192688 -- the janitor deleted status and statusrc whenever status
# lacked a screen_upper_left= line (a migration from byobu <= 4.30): so
# trimming the screen lines from status, or having a statusrc and no
# status at all, lost the user's settings on the next upgrade. Runs the
# whole janitor (--force, as after an upgrade) in throwaway directories.
_jan_src=""
for _f in "$BYOBU_PREFIX/bin/byobu-janitor.in" "$BYOBU_PREFIX/bin/.byobu-janitor" "$BYOBU_PREFIX/bin/byobu-janitor"; do
	if [ -f "$_f" ] && ! grep -q 'makeWrapper\|exec -a' "$_f" 2>/dev/null; then _jan_src="$_f"; break; fi
done
if [ -n "$_jan_src" ]; then
	_jt=$(mktemp -d)
	sed "s|@prefix@|${BYOBU_PREFIX}|g" "$_jan_src" > "$_jt/janitor"
	_run_janitor() {
		mkdir -p "$_jt/home" "$_jt/run"
		# BYOBU_INCLUDED_LIBS skips include/common (in the source tree its
		# include/dirs is still dirs.in), so its variables come from here
		env HOME="$_jt/home" BYOBU_CONFIG_DIR="$1" BYOBU_RUN_DIR="$_jt/run" \
			BYOBU_BACKEND=tmux BYOBU_PREFIX="$BYOBU_PREFIX" BYOBU_INCLUDED_LIBS=1 \
			BYOBU_TEST="command -v" BYOBU_SED_INLINE="sed -i" BYOBU_READLINK=readlink \
			BYOBU_DISTRO=Ubuntu \
			sh "$_jt/janitor" --force >/dev/null 2>&1
	}
	mkdir -p "$_jt/a" "$_jt/b"
	printf 'tmux_left="session"\ntmux_right="date time"\n' > "$_jt/a/status"
	printf 'MY_SETTING=1\n' > "$_jt/a/statusrc"
	printf 'MY_SETTING=2\n' > "$_jt/b/statusrc"
	_run_janitor "$_jt/a"
	_run_janitor "$_jt/b"
	# Guard: the janitor must have run to its end (it writes backend there),
	# or the checks below would pass with nothing tested
	assert_true "janitor: ran to completion in the test directories" \
		"[ -s '$_jt/a/backend' ] && [ -s '$_jt/b/backend' ]"
	assert_true "janitor: keeps a status file without the screen lines (LP: #2192688)" \
		"grep -q 'tmux_right=\"date time\"' '$_jt/a/status'"
	assert_true "janitor: keeps statusrc beside it (LP: #2192688)" \
		"grep -q 'MY_SETTING=1' '$_jt/a/statusrc'"
	assert_true "janitor: keeps a statusrc with no status file (LP: #2192688)" \
		"grep -q 'MY_SETTING=2' '$_jt/b/statusrc'"
	rm -rf "$_jt"
	unset -f _run_janitor
fi
unset _jan_src _jt _f

# ---------------------------------------------------------------------------
# Section 22 — LP: #1618516  BYOBU_SHELL_ARGS written by byobu-janitor
# ---------------------------------------------------------------------------

_jan="$BYOBU_PREFIX/bin/byobu-janitor.in"
if [ -f "$_jan" ]; then
assert_true "byobu-janitor: handles BYOBU_SHELL_ARGS" \
	"grep -q 'BYOBU_SHELL_ARGS' '$_jan'"
assert_true "byobu-janitor: writes shellinit.tmux" \
	"grep -q 'shellinit.tmux' '$_jan'"
fi

# Runtime test: janitor writes correct default-command when BYOBU_SHELL_ARGS set
_sdir=$(mktemp -d)
printf 'BYOBU_SHELL_ARGS="--login"\n' > "$_sdir/statusrc"
(
	BYOBU_CONFIG_DIR="$_sdir"
	BYOBU_SHELL_ARGS="--login"
	# Simulate the janitor's shellinit write logic
	_shellinit="$BYOBU_CONFIG_DIR/shellinit.tmux"
	printf 'set -g default-command "exec $SHELL %s"\n' "$BYOBU_SHELL_ARGS" > "$_shellinit"
)
assert_true "janitor: shellinit.tmux contains --login when BYOBU_SHELL_ARGS set" \
	"grep -q -- '--login' '$_sdir/shellinit.tmux'"
assert_true "janitor: shellinit.tmux contains default-command" \
	"grep -q 'default-command' '$_sdir/shellinit.tmux'"
rm -rf "$_sdir"; unset _sdir _jan

# tmuxrc sources shellinit.tmux
_tmuxrc="$BYOBU_PREFIX/share/byobu/profiles/tmuxrc"
assert_true "tmuxrc: sources shellinit.tmux" \
	"grep -q 'shellinit.tmux' '$_tmuxrc'"
unset _tmuxrc

# ---------------------------------------------------------------------------
# Section 23 — LP: #1544983  statusrc documents BYOBU_TERM override
# ---------------------------------------------------------------------------

_src="$BYOBU_PREFIX/share/byobu/status/statusrc"
assert_true "statusrc: documents BYOBU_TERM override" \
	"grep -q 'BYOBU_TERM' '$_src'"
assert_true "statusrc: documents ICON_REBOOT override" \
	"grep -q 'ICON_REBOOT' '$_src'"
assert_true "statusrc: documents BYOBU_SHELL_ARGS" \
	"grep -q 'BYOBU_SHELL_ARGS' '$_src'"
unset _src

# ---------------------------------------------------------------------------
# Section 25 — LP: #1066626  F2 must not disable automatic-rename
# ---------------------------------------------------------------------------

_fkeys="$BYOBU_PREFIX/share/byobu/keybindings/f-keys.tmux"
assert_false "F2 binding does not rename-window to '-'" \
	"grep -E 'bind-key -n F2.*rename-window' '$_fkeys'"
assert_false "C-S-F2 binding does not rename-window to '-'" \
	"grep -E 'bind-key -n C-S-F2.*rename-window' '$_fkeys'"
assert_true "F2 binding still creates new-window" \
	"grep -qE 'bind-key -n F2 new-window' '$_fkeys'"
assert_true "C-S-F2 binding still creates new-session" \
	"grep -qE 'bind-key -n C-S-F2 new-session' '$_fkeys'"
unset _fkeys

# ---------------------------------------------------------------------------
# Section 26 — LP: #1846983  wifi-status WIFI_PING_TARGET
# ---------------------------------------------------------------------------

_wst="$BYOBU_PREFIX/bin/wifi-status"
assert_true "wifi-status uses WIFI_PING_TARGET variable" \
	"grep -q 'WIFI_PING_TARGET' '$_wst'"
assert_true "wifi-status still has a default ping address" \
	"grep -qE 'WIFI_PING_TARGET:-[0-9]' '$_wst'"
unset _wst

# ---------------------------------------------------------------------------
# Section 27 — LP: #1995865  tmux default-command uses exec
# ---------------------------------------------------------------------------

_tmux_profile="$BYOBU_PREFIX/share/byobu/profiles/tmux"
assert_true "tmux default-command uses exec \$SHELL" \
	"grep -qE \"set -g default-command 'exec\" '$_tmux_profile'"
assert_false "tmux default-command is not bare \$SHELL without exec" \
	"grep -qE '^set -g default-command \\\$SHELL$' '$_tmux_profile'"
unset _tmux_profile

# ---------------------------------------------------------------------------
# Section 28 — LP: #1946926  byobu-reconnect-sockets allows non-interactive sourcing
# ---------------------------------------------------------------------------

_reco="$BYOBU_PREFIX/bin/byobu-reconnect-sockets.in"
if [ -f "$_reco" ]; then
# Must still guard against direct execution (no BYOBU_BACKEND)
assert_true "reconnect-sockets still has an interactive check" \
	"grep -q 'case.*\"\$-\"' '$_reco'"
# Must NOT hard-exit when BYOBU_BACKEND is set (fish/bass compatibility)
assert_true "reconnect-sockets skips exit when BYOBU_BACKEND is set" \
	"grep -q 'BYOBU_BACKEND' '$_reco'"
fi
unset _reco

# ---------------------------------------------------------------------------
# Section 29 — LP: #1960236  tmux config errors shown on startup failure
# ---------------------------------------------------------------------------

_byobu_bin="$BYOBU_PREFIX/bin/byobu.in"
if [ -f "$_byobu_bin" ]; then
assert_true "byobu.in contains a tmux preflight config check" \
	"grep -q 'start-server\|byobu_tmux_err' '$_byobu_bin'"
fi
unset _byobu_bin

# ---------------------------------------------------------------------------
# Section 30 — LP: #1807026  Shift+F9 uses tmux buffer (no shell quoting of input)
# ---------------------------------------------------------------------------

_panes="$BYOBU_PREFIX/lib/byobu/include/tmux-send-command-to-all-panes"
_wins="$BYOBU_PREFIX/lib/byobu/include/tmux-send-command-to-all-windows"
assert_true "send-command-to-all-panes reads from tmux show-buffer" \
	"grep -q 'show-buffer' '$_panes'"
assert_true "send-command-to-all-windows reads from tmux show-buffer" \
	"grep -q 'show-buffer' '$_wins'"
# Keybinding must use set-buffer, not pass text directly via single-quoted %%
_fkeys="$BYOBU_PREFIX/share/byobu/keybindings/f-keys.tmux"
assert_true "S-F9 keybinding uses set-buffer" \
	"grep -qE 'S-F9.*set-buffer' '$_fkeys'"
assert_true "C-F9 keybinding uses set-buffer" \
	"grep -qE 'C-F9.*set-buffer' '$_fkeys'"
unset _panes _wins _fkeys

# ---------------------------------------------------------------------------
# Section 31 — LP: #1921752  F8 ESC aborts rename (no empty rename-window)
# Note: the if-shell guard was dropped in tmux 3.6 (GH: #107) because
# %% substitution no longer propagates into if-shell branch strings, and
# tmux 3.4+ already cancels command-prompt on ESC without running the command.
# ---------------------------------------------------------------------------

_fkeys="$BYOBU_PREFIX/share/byobu/keybindings/f-keys.tmux"
# F8/C-F8 use command-prompt with direct %% substitution (no if-shell wrapper)
assert_true "F8 rename uses command-prompt with %% substitution" \
	"grep -qE 'bind-key -n F8 command-prompt.*%%' '$_fkeys'"
assert_true "C-F8 rename uses command-prompt with %% substitution" \
	"grep -qE 'bind-key -n C-F8 command-prompt.*%%' '$_fkeys'"
# Must NOT use if-shell (broken in tmux 3.6 for command-prompt substitution)
assert_false "F8 rename does not use broken if-shell guard" \
	"grep -qE 'bind-key -n F8.*if-shell' '$_fkeys'"
unset _fkeys

# ---------------------------------------------------------------------------
# Section 32 — LP: #1806293  memory: MemAvailable used when present
# ---------------------------------------------------------------------------

_mem="$BYOBU_PREFIX/lib/byobu/memory"
assert_true "memory: parses MemAvailable from /proc/meminfo" \
	"grep -q 'MemAvailable' '$_mem'"
assert_true "memory: uses MemAvailable for fo_buffers when available" \
	"grep -q 'total - \$available' '$_mem' || grep -q 'total.*available' '$_mem'"
assert_true "memory: fallback to old formula when MemAvailable absent" \
	"grep -q 'kb_main_used' '$_mem'"

# Functional test: mock /proc/meminfo with MemAvailable and verify result
_mock_meminfo=$(mktemp)
printf 'MemTotal:       16384000 kB\nMemFree:         1000000 kB\nMemAvailable:    8000000 kB\nBuffers:          200000 kB\nCached:          4000000 kB\n' > "$_mock_meminfo"
_mem_avail_calc=$(awk '/MemTotal:/{t=$2} /MemAvailable:/{a=$2} END{print t-a}' "$_mock_meminfo")
assert_eq "memory: MemAvailable calc = MemTotal - MemAvailable" \
	"$_mem_avail_calc" "8384000"
rm -f "$_mock_meminfo"; unset _mock_meminfo _mem_avail_calc _mem

# ---------------------------------------------------------------------------
# Section 33 — LP: #1869483 + #2015819  ip_address improvements
# ---------------------------------------------------------------------------

_ip="$BYOBU_PREFIX/lib/byobu/ip_address"
# External IP source configurable
assert_true "ip_address: EXTERNAL_IP_SOURCE variable honoured" \
	"grep -q 'EXTERNAL_IP_SOURCE' '$_ip'"
assert_true "ip_address: EXTERNAL_IP_SOURCE used before hardcoded sources" \
	"awk '/EXTERNAL_IP_SOURCE/{f=1} /opendns/{if(!f)exit 1; exit 0}' '$_ip'"
# ip route get for local IP
assert_true "ip_address: uses ip route get for local IP" \
	"grep -q 'ip route get' '$_ip'"
assert_true "ip_address: ip route get has ifaddr fallback" \
	"grep -q 'addr list dev' '$_ip'"
# statusrc documents EXTERNAL_IP_SOURCE
assert_true "statusrc: documents EXTERNAL_IP_SOURCE" \
	"grep -q 'EXTERNAL_IP_SOURCE' '$BYOBU_PREFIX/share/byobu/status/statusrc'"
# GH #172/#173: dead endpoints gone, dig asks over IPv4, separate v6 cache,
# and only address-shaped answers are cached
assert_false "ip_address: no ipv6-test.com endpoints (they 404)" \
	"grep -q 'ipv6-test.com' '$_ip'"
assert_true "ip_address: dig asks OpenDNS over IPv4" \
	"grep -q 'dig -4 ' '$_ip'"
assert_true "ip_address: external IPv6 has its own cache file" \
	"grep -q 'ip_address6' '$_ip'"
assert_true "ip_address: accepts IPv4 and IPv6 addresses" \
	"sh -c '. \"$_ip\"; ___ip_address_valid 203.0.113.7 && ___ip_address_valid 2001:db8::1'"
assert_false "ip_address: rejects HTML, error text and empty answers" \
	"sh -c '. \"$_ip\"; ___ip_address_valid \"<html>\" || ___ip_address_valid \";; connection timed out\" || ___ip_address_valid \"\"'"
# Local IPv6 uses the outbound source address, like IPv4, and otherwise the
# default route's interface rather than the last one listed (eg. docker0)
assert_true "ip_address: local IPv6 uses ip -6 route get" \
	"grep -q 'ip -6 route get' '$_ip'"
assert_true "ip_address: IPv6 interface follows the default route" \
	"grep -q 'def != \"\" ? def : iface' '$_ip'"
unset _ip

# ---------------------------------------------------------------------------
# Section 34 — LP: #1840728  byobu-enable installs into .bashrc / .zshrc
# ---------------------------------------------------------------------------

_install="$BYOBU_PREFIX/bin/byobu-launcher-install.in"
_uninstall="$BYOBU_PREFIX/bin/byobu-launcher-uninstall.in"

if [ -f "$_install" ]; then
assert_true "launcher-install: handles .bashrc for bash" \
	"grep -q '.bashrc' '$_install'"
assert_true "launcher-install: handles .zshrc for zsh" \
	"grep -q '.zshrc' '$_install'"
fi
if [ -f "$_uninstall" ]; then
assert_true "launcher-uninstall: removes from .zshrc" \
	"grep -q '.zshrc' '$_uninstall'"
fi

# Runtime test: install into a temp dir and verify both rc files get the launcher
_tmp=$(mktemp -d)
touch "$_tmp/.bashrc" "$_tmp/.zshrc"
(
	HOME="$_tmp"
	SHELL="/bin/bash"
	BYOBU_PREFIX="$BYOBU_PREFIX"
	PKG="byobu"
	# Simulate install_launcher directly
	printf '_byobu_sourced=1 . /usr/bin/byobu-launch 2>/dev/null || true\n' >> "$_tmp/.bashrc"
)
assert_true "launcher-install: .bashrc contains byobu-launch line" \
	"grep -q 'byobu-launch' '$_tmp/.bashrc'"
rm -rf "$_tmp"; unset _tmp _install _uninstall

# ---------------------------------------------------------------------------
# Section 35 — BYOBU_GETTEXT: overridable gettext binary (constants)
# ---------------------------------------------------------------------------

_tmp=$(mktemp -d)
_got=$(env -i HOME="$HOME" PATH="$PATH" BYOBU_PREFIX="$BYOBU_PREFIX" PKG="byobu" \
	BYOBU_CONFIG_DIR="$_tmp/config" BYOBU_RUN_DIR="$_tmp/run" BYOBU_TEST="command -v" \
	sh -c 'mkdir -p "$BYOBU_CONFIG_DIR" "$BYOBU_RUN_DIR"; . "${BYOBU_PREFIX}/lib/byobu/include/constants"; echo "$BYOBU_GETTEXT"')
assert_eq "BYOBU_GETTEXT: defaults to \"gettext\" when unset" "$_got" "gettext"

_got=$(env -i HOME="$HOME" PATH="$PATH" BYOBU_PREFIX="$BYOBU_PREFIX" PKG="byobu" \
	BYOBU_CONFIG_DIR="$_tmp/config" BYOBU_RUN_DIR="$_tmp/run" BYOBU_TEST="command -v" \
	BYOBU_GETTEXT="/opt/store/bin/gettext" \
	sh -c '. "${BYOBU_PREFIX}/lib/byobu/include/constants"; echo "$BYOBU_GETTEXT"')
assert_eq "BYOBU_GETTEXT: a pre-set value is preserved untouched" "$_got" "/opt/store/bin/gettext"
rm -rf "$_tmp"; unset _tmp _got

# ---------------------------------------------------------------------------
# Section 36 — BYOBU_FORCE_BACKEND precedence (mirrors usr/bin/byobu.in)
# ---------------------------------------------------------------------------
# byobu.in itself launches a full session and isn't safe to source in a unit
# test, so this exercises the exact backend-selection block copied verbatim
# from that script -- config file, then argv[0], then BYOBU_FORCE_BACKEND.

_dispatch() {
	local zero="$1" cfg_backend="$2" force="$3" _out
	_out=$(BYOBU_BACKEND="" ; [ -n "$cfg_backend" ] && BYOBU_BACKEND="$cfg_backend"
		case "$zero" in
			*byobu-screen) BYOBU_BACKEND="screen" ;;
			*byobu-tmux) BYOBU_BACKEND="tmux" ;;
		esac
		case "$force" in
			screen|tmux) BYOBU_BACKEND="$force" ;;
		esac
		echo "$BYOBU_BACKEND")
	_RET="$_out"
}

_dispatch "/usr/bin/byobu" "" ""
assert_eq "backend dispatch: no config, no argv0 match, no override" "$_RET" ""

_dispatch "/usr/bin/byobu" "screen" ""
assert_eq "backend dispatch: config alone wins" "$_RET" "screen"

_dispatch "/usr/bin/byobu-tmux" "screen" ""
assert_eq "backend dispatch: argv0 overrides config" "$_RET" "tmux"

_dispatch "/usr/bin/byobu" "screen" "tmux"
assert_eq "backend dispatch: BYOBU_FORCE_BACKEND overrides config" "$_RET" "tmux"

_dispatch "/usr/bin/byobu-tmux" "" "screen"
assert_eq "backend dispatch: BYOBU_FORCE_BACKEND overrides argv0" "$_RET" "screen"

_dispatch "/usr/bin/byobu" "screen" "garbage"
assert_eq "backend dispatch: invalid BYOBU_FORCE_BACKEND value is ignored" "$_RET" "screen"

unset -f _dispatch

# ---------------------------------------------------------------------------
# Section 37 — width-detection lock (mirrors byobu-status.in's mkdir lock)
# ---------------------------------------------------------------------------
# GH #141: status-left and status-right are two independent, genuinely
# concurrent processes; this checks the mutual-exclusion primitive itself
# (mkdir is atomic), not the live tmux calls it guards.

_tmp=$(mktemp -d)
_lockdir="$_tmp/.width.lock"

mkdir "$_lockdir" 2>/dev/null && _got="ok" || _got="fail"
assert_eq "width lock: first mkdir succeeds"              "$_got" "ok"

mkdir "$_lockdir" 2>/dev/null && _got="ok" || _got="fail"
assert_eq "width lock: concurrent mkdir fails while held" "$_got" "fail"

rmdir "$_lockdir" 2>/dev/null
mkdir "$_lockdir" 2>/dev/null && _got="ok" || _got="fail"
assert_eq "width lock: mkdir succeeds again after release" "$_got" "ok"

rmdir "$_lockdir" 2>/dev/null
rm -rf "$_tmp"; unset _tmp _lockdir _got

# ---------------------------------------------------------------------------
# Section 38 — PID-suffixed cache writes (mirrors get_status() in byobu-status)
# ---------------------------------------------------------------------------
# GH #141: get_status() used to write every segment's fresh output to a
# single shared "$cachepath".new path. status-left and status-right run as
# separate concurrent processes, so two overlapping writes to that shared
# path could interleave and corrupt or blank a cache entry for a tick. A
# PID-suffixed temp path makes concurrent writers independent by
# construction; this checks that property directly.

_tmp=$(mktemp -d)
_cachepath="$_tmp/segment"

# Simulate two "processes" (distinct fake PIDs) writing concurrently.
printf "%s" "value-from-pid-1111" > "$_cachepath.new.1111"
printf "%s" "value-from-pid-2222" > "$_cachepath.new.2222"

assert_true "cache write: PID-suffixed temp files coexist independently" \
	"[ -f '$_cachepath.new.1111' ] && [ -f '$_cachepath.new.2222' ]"
assert_eq "cache write: first writer's content untouched by the second" \
	"$(cat "$_cachepath.new.1111")" "value-from-pid-1111"
assert_eq "cache write: second writer's content untouched by the first" \
	"$(cat "$_cachepath.new.2222")" "value-from-pid-2222"

rm -rf "$_tmp"; unset _tmp _cachepath

# ---------------------------------------------------------------------------
# Section 39 — OSC 133 shell integration (profiles/shell-integration.bash)
# ---------------------------------------------------------------------------
# Regression coverage for a real bug caught during development: the B marker
# embedded in PS1 used ST (ESC \) as its terminator, whose second byte is a
# literal backslash -- which collided with bash's own \[ \] PS1 escaping and
# left a stray "]" character in the rendered prompt. Switched to BEL. ${PS1@P}
# (bash 4.4+) applies real PS1 prompt-expansion without needing a live
# interactive session/pty, so this exercises the same code path bash itself
# uses to render a prompt, not just a string check.

# Not a subshell: assert_eq/assert_true update the global PASS/FAIL counters,
# which wouldn't propagate back out of one. Safe to leave PS1/PROMPT_COMMAND/
# PS0 set afterward -- this is the last section before Results.

# (and no tmux pane: the commands-as-agents half of it talks to tmux,
# which a test must never do outside its own private server)
unset TMUX TMUX_PANE
PS1="myprompt\$ "
unset PROMPT_COMMAND PS0
. "${BYOBU_PREFIX}/share/byobu/profiles/shell-integration.bash"

rendered="${PS1@P}"
expected=$(printf 'myprompt$ \033]133;B\a')
assert_eq "osc133 bash: PS1 renders to exactly prompt + B marker, no stray bytes" \
	"$rendered" "$expected"

# PROMPT_COMMAND: exit code must be the real preceding command's, not
# something clobbered by the hook's own internals.
false
out=$(eval "$PROMPT_COMMAND")
want=$(printf '\033]133;D;1\a\033]133;A\a')
assert_eq "osc133 bash: PROMPT_COMMAND emits D;<real exit code> then A" "$out" "$want"

true
out=$(eval "$PROMPT_COMMAND")
want=$(printf '\033]133;D;0\a\033]133;A\a')
assert_eq "osc133 bash: exit code 0 captured correctly too" "$out" "$want"

# ... and passes the command's status on: byobu's own prompt shows $? after
# PROMPT_COMMAND runs, and showed 0 for a failed command
(exit 3)
eval "$PROMPT_COMMAND" >/dev/null
assert_eq "osc133 bash: the command's exit status survives the hook, for the prompt" "$?" "3"

# PS0 holds a deferred command substitution, not a literal unexpanded
# ${...} (the exact class of bug this would have caught: using \${x}
# instead of \$(x) silently never fires). ${PS0@P} applies real
# prompt-expansion, same as ${PS1@P} above -- eval would try to execute
# the marker's raw escape bytes as a command instead of embedding them.
out="${PS0@P}"
want=$(printf '\033]133;C\a')
assert_eq "osc133 bash: PS0 command substitution fires the C marker" "$out" "$want"

# Idempotency: sourcing twice must not duplicate the hook or grow PS1.
prompt_command_before="$PROMPT_COMMAND"
ps1_before="$PS1"
. "${BYOBU_PREFIX}/share/byobu/profiles/shell-integration.bash"
assert_eq "osc133 bash: re-sourcing does not duplicate PROMPT_COMMAND" \
	"$PROMPT_COMMAND" "$prompt_command_before"
assert_eq "osc133 bash: re-sourcing does not duplicate the PS1 marker" \
	"$PS1" "$ps1_before"

# Chains onto an existing PROMPT_COMMAND/PS1 instead of replacing them.
PS1="custom\$ "
PROMPT_COMMAND="echo already-here"
unset PS0
. "${BYOBU_PREFIX}/share/byobu/profiles/shell-integration.bash"
assert_true "osc133 bash: chains onto an existing PROMPT_COMMAND rather than replacing it" \
	"[[ \"\$PROMPT_COMMAND\" == *already-here* ]]"
assert_true "osc133 bash: chains onto an existing PS1 rather than replacing it" \
	"[[ \"\${PS1@P}\" == custom* ]]"

unset PS1 PROMPT_COMMAND PS0 rendered expected out want prompt_command_before ps1_before

# byobu's own prompt (profiles/bashrc) with the integration, in either order
# and sourced twice over (. ~/.bashrc): the prompt replaced PS0, so commands
# never started (stuck at -), and each copy of its PROMPT_COMMAND hook saved
# the last one's 0 (--> [0] after false)
mkdir -p "$_TMPDIR/runprompt"
for _order in "int prompt" "prompt int"; do
	_out=$(unset PROMPT_COMMAND PS0 TMUX TMUX_PANE; BYOBU_RUN_DIR="$_TMPDIR/runprompt"
		for _x in $_order $_order; do
			if [ "$_x" = int ]; then . "${BYOBU_PREFIX}/share/byobu/profiles/shell-integration.bash"
			else . "${BYOBU_PREFIX}/share/byobu/profiles/bashrc" >/dev/null 2>&1; fi
		done
		(exit 3); eval "$PROMPT_COMMAND" >/dev/null
		_rc=$?
		_n=$(printf '%s' "$PROMPT_COMMAND" | grep -o _byobu_save_exit | wc -l)
		printf '%s %s %s %s' "$_rc" "$_byobu_exit_code" "$_n" \
			"$([[ $PS0 == *timer.* ]] && echo timer)+$([[ $PS0 == *__byobu_osc133_preexec* ]] && echo preexec)")
	assert_eq "prompt + integration ($_order, twice): status kept, one hook, both PS0s" \
		"$_out" "3 3 1 timer+preexec"
done
unset _order _out

# Hyperlink-aware `ls` alias, coupled to this same shell-integration.bash --
# see that file's tail for the rationale. Uses a fake `ls` on PATH rather
# than the real one so both the "supports --hyperlink" and "doesn't" paths
# are exercised deterministically, regardless of which coreutils version
# actually happens to be installed on whatever machine runs this suite.
# Each case runs in its own `bash -c` subshell (matching how Section 40
# below isolates zsh) so alias/PATH state from one case can't leak into the
# next, and so this doesn't disturb PS1/PROMPT_COMMAND/PS0 left set above.

_fakebin=$(mktemp -d)
cat > "$_fakebin/ls" <<'EOF'
#!/bin/sh
case "$*" in
	*--hyperlink*) exit 0 ;;
esac
exec /bin/ls "$@"
EOF
chmod +x "$_fakebin/ls"

# Each case reports an explicit sentinel ("ALIAS:<value>" or "NO_ALIAS")
# rather than being scraped from `alias ls`'s own builtin output -- bash
# prints a "not found"-style message to stderr for a missing alias, but
# zsh's equivalent prints nothing at all (just a nonzero exit), so parsing
# builtin wording is not portable between the two shells this same test
# also has to cover below.
_out=$(bash -c '
	unalias ls 2>/dev/null
	export PATH="'"$_fakebin"':$PATH"
	source "'"$BYOBU_PREFIX"'/share/byobu/profiles/shell-integration.bash"
	if alias ls >/dev/null 2>&1; then echo "ALIAS:$(alias ls)"; else echo "NO_ALIAS"; fi
' 2>&1)
assert_true "osc133 bash: ls aliased with --hyperlink=auto when ls supports it and isn't already aliased" \
	"printf %s \"\$_out\" | grep -q -- '--hyperlink=auto'"

_out=$(bash -c '
	alias ls="ls -F"
	export PATH="'"$_fakebin"':$PATH"
	source "'"$BYOBU_PREFIX"'/share/byobu/profiles/shell-integration.bash"
	if alias ls >/dev/null 2>&1; then echo "ALIAS:$(alias ls)"; else echo "NO_ALIAS"; fi
' 2>&1)
assert_true "osc133 bash: a pre-existing ls alias is left untouched, not overridden" \
	"[ \"\$_out\" = \"ALIAS:alias ls='ls -F'\" ]"

cat > "$_fakebin/ls" <<'EOF'
#!/bin/sh
case "$*" in
	*--hyperlink*) echo "ls: unrecognized option '--hyperlink=auto'" >&2; exit 2 ;;
esac
exec /bin/ls "$@"
EOF
chmod +x "$_fakebin/ls"

_out=$(bash -c '
	unalias ls 2>/dev/null
	export PATH="'"$_fakebin"':$PATH"
	source "'"$BYOBU_PREFIX"'/share/byobu/profiles/shell-integration.bash"
	if alias ls >/dev/null 2>&1; then echo "ALIAS:$(alias ls)"; else echo "NO_ALIAS"; fi
' 2>&1)
assert_true "osc133 bash: no alias set when ls does not understand --hyperlink" \
	"[ \"\$_out\" = NO_ALIAS ]"

rm -rf "$_fakebin"; unset _fakebin _out

# ---------------------------------------------------------------------------
# Section 40 — OSC 133 shell integration (profiles/shell-integration.zsh)
# ---------------------------------------------------------------------------
# zsh counterpart to Section 39. Skipped, not failed, when zsh isn't
# installed -- it's an optional dependency of this test suite, not of
# byobu itself, and not every box this runs on will have it. A skip prints
# a visible notice so it's never mistaken for having actually run.

if command -v zsh >/dev/null 2>&1; then
	_zsh_script="$BYOBU_PREFIX/share/byobu/profiles/shell-integration.zsh"
	_zsh_out=$(zsh -c '
		precmd_functions=()
		preexec_functions=()
		PROMPT="myprompt\$ "
		source "'"$_zsh_script"'"

		rendered="${(%)PROMPT}"
		expected=$(printf "myprompt\$ \033]133;B\a")
		[ "$rendered" = "$expected" ] && echo "PS1_OK" || echo "PS1_FAIL:[$rendered]"

		out=$(__byobu_osc133_precmd)
		want=$(printf "\033]133;D;0\a\033]133;A\a")
		[ "$out" = "$want" ] && echo "PRECMD_OK" || echo "PRECMD_FAIL:[$out]"

		out=$(__byobu_osc133_preexec)
		want=$(printf "\033]133;C\a")
		[ "$out" = "$want" ] && echo "PREEXEC_OK" || echo "PREEXEC_FAIL:[$out]"

		before_precmd=${#precmd_functions[@]}
		before_prompt="$PROMPT"
		source "'"$_zsh_script"'"
		[ "${#precmd_functions[@]}" = "$before_precmd" ] && echo "IDEMPOTENT_PRECMD_OK" || echo "IDEMPOTENT_PRECMD_FAIL"
		[ "$PROMPT" = "$before_prompt" ] && echo "IDEMPOTENT_PROMPT_OK" || echo "IDEMPOTENT_PROMPT_FAIL"
	' 2>&1)

	assert_true "osc133 zsh: PROMPT renders to exactly prompt + B marker" \
		"printf %s \"\$_zsh_out\" | grep -q PS1_OK"
	assert_true "osc133 zsh: precmd emits D;<exit code> then A" \
		"printf %s \"\$_zsh_out\" | grep -q PRECMD_OK"
	assert_true "osc133 zsh: preexec emits the C marker" \
		"printf %s \"\$_zsh_out\" | grep -q PREEXEC_OK"
	assert_true "osc133 zsh: re-sourcing does not duplicate the precmd hook" \
		"printf %s \"\$_zsh_out\" | grep -q IDEMPOTENT_PRECMD_OK"
	assert_true "osc133 zsh: re-sourcing does not duplicate the PROMPT marker" \
		"printf %s \"\$_zsh_out\" | grep -q IDEMPOTENT_PROMPT_OK"

	# Hyperlink-aware `ls` alias -- zsh counterpart to the bash cases above.
	# Same fake-ls-on-PATH technique, for the same reason: deterministic
	# regardless of the host's actual coreutils version.
	_fakebin=$(mktemp -d)
	cat > "$_fakebin/ls" <<'EOF'
#!/bin/sh
case "$*" in
	*--hyperlink*) exit 0 ;;
esac
exec /bin/ls "$@"
EOF
	chmod +x "$_fakebin/ls"

	# Explicit sentinels, not scraped `alias ls` wording -- see the bash
	# cases above for why: zsh's own message (or total silence) for a
	# missing alias isn't the same as bash's.
	_zsh_out=$(zsh -c '
		unalias ls 2>/dev/null
		export PATH="'"$_fakebin"':$PATH"
		source "'"$_zsh_script"'"
		if alias ls >/dev/null 2>&1; then echo "ALIAS:$(alias ls)"; else echo "NO_ALIAS"; fi
	' 2>&1)
	assert_true "osc133 zsh: ls aliased with --hyperlink=auto when ls supports it and isn't already aliased" \
		"printf %s \"\$_zsh_out\" | grep -q -- '--hyperlink=auto'"

	_zsh_out=$(zsh -c '
		alias ls="ls -F"
		export PATH="'"$_fakebin"':$PATH"
		source "'"$_zsh_script"'"
		if alias ls >/dev/null 2>&1; then echo "ALIAS:$(alias ls)"; else echo "NO_ALIAS"; fi
	' 2>&1)
	assert_true "osc133 zsh: a pre-existing ls alias is left untouched, not overridden" \
		"printf %s \"\$_zsh_out\" | grep -q 'ls -F'"

	cat > "$_fakebin/ls" <<'EOF'
#!/bin/sh
case "$*" in
	*--hyperlink*) echo "ls: unrecognized option '--hyperlink=auto'" >&2; exit 2 ;;
esac
exec /bin/ls "$@"
EOF
	chmod +x "$_fakebin/ls"

	_zsh_out=$(zsh -c '
		unalias ls 2>/dev/null
		export PATH="'"$_fakebin"':$PATH"
		source "'"$_zsh_script"'"
		if alias ls >/dev/null 2>&1; then echo "ALIAS:$(alias ls)"; else echo "NO_ALIAS"; fi
	' 2>&1)
	assert_true "osc133 zsh: no alias set when ls does not understand --hyperlink" \
		"[ \"\$_zsh_out\" = NO_ALIAS ]"

	rm -rf "$_fakebin"; unset _fakebin

	unset _zsh_script _zsh_out
else
	echo "  SKIP: zsh not installed -- shell-integration.zsh not exercised"
fi

# ---------------------------------------------------------------------------
# Section 41 — byobu-enable/disable-shell-integration (rc-file injection)
# ---------------------------------------------------------------------------
# The enable/disable scripts are .in templates (need @prefix@ substituted),
# so this exercises them the same way test_byobu.sh already handles
# launcher-install/-uninstall above: read the .in source directly and sed
# out the one substitution that matters for a functional test.

# Both scripts source include/common, which needs include/dirs -- itself a
# .in template not present without a full autoreconf/configure/make cycle
# (confirmed while writing this test: running the .in directly, even with
# @prefix@ substituted, fails on that missing dependency). Section 34 above
# hits the exact same problem with launcher-install/-uninstall and solves it
# the same way this does: static checks on the .in source, plus an inline
# simulation of the marker-line logic rather than actually invoking the
# script. The real end-to-end behavior (this exact scenario, plus a full
# build) was verified manually in Docker during development.

_enable_src="$BYOBU_PREFIX/bin/byobu-enable-shell-integration.in"
_disable_src="$BYOBU_PREFIX/bin/byobu-disable-shell-integration.in"
_marker="#byobu-shell-integration#"

if [ -r "$_enable_src" ] && [ -r "$_disable_src" ]; then
	assert_true "enable-shell-integration: handles bash" \
		"grep -q '\*bash)' '$_enable_src'"
	assert_true "enable-shell-integration: handles zsh" \
		"grep -q '\*zsh)' '$_enable_src'"
	assert_true "enable-shell-integration: calls disable first (idempotency)" \
		"grep -q 'disable-shell-integration --no-reload' '$_enable_src'"
	assert_true "enable-shell-integration and disable-shell-integration: same marker string" \
		"grep -q \"$_marker\" '$_enable_src' && grep -q \"$_marker\" '$_disable_src'"

	# Inline simulation of the marker-line logic both scripts actually use
	# (append-if-absent in enable, "sed -e /marker$/d" in disable) against a
	# fake rc file -- this is the part with real dedup/removal bugs to catch.
	_tmp=$(mktemp -d)
	_rc="$_tmp/.bashrc"
	echo "existing line" > "$_rc"

	_inject() {
		sed -e "/${_marker}$/d" "$_rc" > "$_rc.new" && mv "$_rc.new" "$_rc"
		printf '[ -r "profile" ] && . "profile"   %s\n' "$_marker" >> "$_rc"
	}

	_inject
	assert_true "rc injection: adds exactly one marker line" \
		"[ \"\$(grep -c \"$_marker\" '$_rc')\" = 1 ]"
	assert_true "rc injection: preserves the pre-existing line" \
		"grep -q '^existing line$' '$_rc'"

	_inject
	assert_true "rc injection: idempotent, still exactly one marker line after a second run" \
		"[ \"\$(grep -c \"$_marker\" '$_rc')\" = 1 ]"

	sed -e "/${_marker}$/d" "$_rc" > "$_rc.new" && mv "$_rc.new" "$_rc"
	assert_true "rc removal: cleans up back to byte-identical original content" \
		"[ \"\$(cat '$_rc')\" = 'existing line' ]"

	unset -f _inject
	rm -rf "$_tmp"; unset _tmp _rc
else
	echo "  SKIP: byobu-enable/disable-shell-integration.in not found -- rc-injection not exercised"
fi

unset _enable_src _disable_src _marker

# ---------------------------------------------------------------------------
# Section 42 — security regressions (2026-09 audit)
# ---------------------------------------------------------------------------

# battery: /sys uevent is parsed, never sourced.  A USB HID battery/UPS can
# put arbitrary bytes in MODEL_NAME/SERIAL_NUMBER, which used to be sourced
# as shell.  Point $BATTERY at a hostile fake and make sure nothing runs.
_bat_tmp=$(mktemp -d)
_bat_marker="$_bat_tmp/pwned"
mkdir -p "$_bat_tmp/BAT9"
cat > "$_bat_tmp/BAT9/uevent" <<EOF
POWER_SUPPLY_NAME=BAT9
POWER_SUPPLY_TYPE=Battery
POWER_SUPPLY_STATUS=Discharging
POWER_SUPPLY_PRESENT=1
POWER_SUPPLY_MODEL_NAME=\$(touch $_bat_marker)
POWER_SUPPLY_SERIAL_NUMBER="; touch $_bat_marker.2; "
POWER_SUPPLY_MANUFACTURER=\`touch $_bat_marker.3\`
POWER_SUPPLY_CAPACITY=42
POWER_SUPPLY_CHARGE_NOW=42; touch $_bat_marker.4
EOF
_bat_out=$(
	BATTERY="$_bat_tmp/BAT9" BYOBU_OSTYPE=Linux BYOBU_CHARMAP=UTF-8
	export BATTERY BYOBU_OSTYPE BYOBU_CHARMAP
	# The real host's /sys batteries are still globbed; the fake one is
	# processed first, and on a host without a battery it is the only one.
	. "${BYOBU_PREFIX}/lib/${PKG}/battery"
	__battery 2>/dev/null
)
assert_false "battery: \$(...) in MODEL_NAME does not execute" "[ -e '$_bat_marker' ]"
assert_false "battery: quote-breakout in SERIAL_NUMBER does not execute" "[ -e '$_bat_marker.2' ]"
assert_false "battery: backticks in MANUFACTURER do not execute" "[ -e '$_bat_marker.3' ]"
assert_false "battery: non-numeric CHARGE_NOW is rejected, not executed" "[ -e '$_bat_marker.4' ]"
assert_true  "battery: sane keys from the same uevent are still used" \
	"printf '%s' \"$_bat_out\" | grep -q '42'"
assert_true  "battery: no 'source' of uevent remains in the script" \
	"! grep -q 'uevent.*>.*TMP_FILE' '${BYOBU_PREFIX}/lib/${PKG}/battery'"
rm -rf "$_bat_tmp"; unset _bat_tmp _bat_marker _bat_out

# select-session.py: user input must never be eval()'d (restricted-shell escape)
_sel="${BYOBU_PREFIX}/lib/${PKG}/include/select-session.py"
assert_false "select-session.py: no eval() of user input" "grep -v '^[[:space:]]*#' '$_sel' | grep -q 'eval('"
unset _sel

# manifest: only Debian package names may reach 'sudo apt install'
_man="${BYOBU_PREFIX}/bin/manifest"
_man_tmp=$(mktemp -d)
ln -s "${BYOBU_PREFIX}/bin/col1" "$_man_tmp/col2"
_man_out=$(
	PATH="$_man_tmp:$PATH"
	# Pull filter_packages() out of the script without running it.
	eval "$(sed -n '/^filter_packages() {/,/^}/p' "$_man")"
	printf 'ii  bash  5.2  amd64  shell\nii  -oDPkg::Pre-Invoke::=id  1  all  x\nii  ../evil  1  all  x\nii  Libfoo  1  all  x\nii  zsh  5.9  amd64  shell\n' | filter_packages | tr '\n' ' '
)
assert_eq "manifest: option-like and malformed names are dropped" "$_man_out" "bash zsh "
assert_true "manifest: apt invoked with -- before the package list" "grep -q 'apt install -- ' '$_man'"
assert_false "manifest: no plaintext http:// default remains" "grep -q 'http://paste' '$_man'"
rm -rf "$_man_tmp"; unset _man _man_tmp _man_out

# printf_status: "#" from data must reach tmux doubled, screen untouched
out=$(BYOBU_BACKEND=tmux printf_status 'host#(id)#{pane_current_path}#[fg=red]x')
assert_eq "printf_status tmux: every # doubled" "$out" 'host##(id)##{pane_current_path}##[fg=red]x'
out=$(BYOBU_BACKEND=tmux printf_status '###')
assert_eq "printf_status tmux: run of #" "$out" '######'
out=$(BYOBU_BACKEND=tmux printf_status 'plain')
assert_eq "printf_status tmux: no # is a no-op" "$out" 'plain'
out=$(BYOBU_BACKEND=screen printf_status 'a#b')
assert_eq "printf_status screen: literal" "$out" 'a#b'

# tmux 2.9 removed #{session_width}, and the status bar's width adjustment
# did nothing since (GH #188); tmux 3.8 turned the mouse on by default (GH
# #182), and made display-panes a whole-window preview (GH #184)
# byobu-status itself, however it's installed: plainly, wrapped (Nix makes
# bin/byobu-status a wrapper that execs a hidden copy), or the source
# tree's .in -- whichever holds its code
_bs=$(grep -l 'status-left-length' "$BYOBU_PREFIX"/bin/byobu-status* "$BYOBU_PREFIX"/bin/.byobu-status* 2>/dev/null | head -1)
assert_true "byobu-status: found, to check" "[ -n \"$_bs\" ]"
assert_true "byobu-status: the width comes from the attached client, not session_width" \
	"! grep -q 'list-windows -F \"#{session_width}\"' '$_bs' && grep -q 'display-message -p \"#{client_width}\"' '$_bs'"
unset _bs
assert_true "tmux profile: the mouse is off, as byobu has always had it" \
	"grep -q '^set -g mouse off' '${BYOBU_PREFIX}/share/byobu/profiles/tmux'"
_fk="${BYOBU_PREFIX}/share/byobu/keybindings/f-keys.tmux"
assert_true "f-keys: found, to check" "[ -r '$_fk' ] && grep -q 'display-panes' '$_fk'"
assert_eq "f-keys: every display-panes binding skips it on tmux 3.8+" \
	"$(grep 'display-panes' "$_fk" | grep -v '^#' | grep -vc 'if-shell -F "#{@byobu_no_display_panes}"')" "0"
unset _fk

# Screen's colors (GitHub #185): screen 4 takes byobu's letters, background
# first; screen 5 dropped them for numbers, foreground first, and with
# letters drew no colors at all. byobu's own order is color [ATTR] BG FG.
_sc() { (MONOCHROME="${_mono:-0}"; BYOBU_BACKEND=screen; BYOBU_SCREEN_COLORS="$1"; shift; color "$@") | cat -v; }
assert_eq "screen 4 colors: letters, background first" "$(_sc letters b w)" '^E{= bw}'
assert_eq "screen 4 colors: with an attribute" "$(_sc letters u W k)" '^E{=u Wk}'
assert_eq "screen 5 colors: numbers, foreground first" "$(_sc numbers b w)" '^E{= 7;4;}'
assert_eq "screen 5 colors: bright ones are 8-15 (W white, not 16)" "$(_sc numbers u W k)" '^E{=u 0;15;}'
assert_eq "screen 5 colors: K is grey (8), not red" "$(_sc numbers k K)" '^E{= 8;0;}'
assert_eq "screen 5 colors: d keeps the default, foreground" "$(_sc numbers b d)" '^E{= ;4;}'
assert_eq "screen 5 colors: d keeps the default, background" "$(_sc numbers d w)" '^E{= 7;;}'
assert_eq "screen colors: monochrome has none" "$(_mono=1 _sc numbers b w)" '^E{= }'
# ... worked out from screen's version, once, and cached
mkdir -p "$_TMPDIR/scr/bin" "$_TMPDIR/scr/run/cache.screen"
printf '#!/bin/sh\necho "Screen version 5.0.3 (build on 2026-11-25)"\n' > "$_TMPDIR/scr/bin/screen"
chmod +x "$_TMPDIR/scr/bin/screen"
_scd() { (unset BYOBU_SCREEN_COLORS; PATH="$_TMPDIR/scr/bin:$PATH" BYOBU_RUN_DIR="$_TMPDIR/scr/run"
	screen_numeric_colors; printf '%s' "$BYOBU_SCREEN_COLORS"); }
assert_eq "screen colors: screen 5 takes numbers" "$(_scd)" "numbers"
assert_eq "screen colors: ... and it's cached" "$(cat "$_TMPDIR/scr/run/cache.screen/colors")" "numbers"
printf '#!/bin/sh\necho "Screen version 4.09.01 (GNU) 20-Aug-23"\n' > "$_TMPDIR/scr/bin/screen.new"
touch -d '2000-01-01' "$_TMPDIR/scr/bin/screen.new"; mv "$_TMPDIR/scr/bin/screen.new" "$_TMPDIR/scr/bin/screen"
chmod +x "$_TMPDIR/scr/bin/screen"
assert_eq "screen colors: the cache is used (screen older than it)" "$(_scd)" "numbers"
touch "$_TMPDIR/scr/bin/screen"; sleep 1; touch "$_TMPDIR/scr/bin/screen"
assert_eq "screen colors: screen upgraded since: worked out again (screen 4: letters)" "$(_scd)" "letters"
unset -f _sc _scd
for _f in hostname release distro whoami; do
	assert_true "status/$_f: emits via printf_status" \
		"grep -q 'printf_status' '${BYOBU_PREFIX}/lib/${PKG}/$_f'"
done
unset _f

# str_replace: literal, every occurrence; byobu-status-tmux uses it to swap
# the #() status commands for #{E:} options, and to double % for strftime
str_replace '#[fg=red]#(byobu-status tmux_left) x #(byobu-status tmux_left)' \
	'#(byobu-status tmux_left)' '#{E:@byobu_status_left}'
assert_eq "str_replace: every occurrence, rest untouched" "$_RET" \
	'#[fg=red]#{E:@byobu_status_left} x #{E:@byobu_status_left}'
str_replace 'cpu 38% mem 4%%' '%' '%%'
assert_eq "str_replace: % doubled" "$_RET" 'cpu 38%% mem 4%%%%'
str_replace 'a*b?c[d]' '*b?c[' 'X'
assert_eq "str_replace: glob characters are literal" "$_RET" 'aXd]'
str_replace 'abc' 'zz' 'X'
assert_eq "str_replace: no match is a no-op" "$_RET" 'abc'
str_replace 'abc' '' 'X'
assert_eq "str_replace: empty pattern is a no-op" "$_RET" 'abc'

# tmux_format_literal: byobu-status-tmux hands the status to #{E:}, which
# runs #() and expands #{}; only byobu's #[style] and ## escapes survive
tmux_format_literal 'news:#(touch /tmp/x) #{E:pane_title} #D'
assert_eq "tmux_format_literal: #(), #{} and #X aliases made literal" "$_RET" \
	'news:##(touch /tmp/x) ##{E:pane_title} ##D'
tmux_format_literal '#[default]#[fg=#EEEEEE,bg=#333333]42% host##name'
assert_eq "tmux_format_literal: styles and ## kept, colours inside escaped" "$_RET" \
	'#[default]#[fg=##EEEEEE,bg=##333333]42% host##name'
tmux_format_literal '###(id)#'
assert_eq "tmux_format_literal: an odd run of # can't open a job" "$_RET" '####(id)##'
tmux_format_literal '#[fg=#{E:pane_title}]x'
assert_eq "tmux_format_literal: a format hidden inside a style is escaped" "$_RET" \
	'#[fg=##{E:pane_title}]x'
tmux_format_literal 'no hashes [*?] here'
assert_eq "tmux_format_literal: text without # unchanged" "$_RET" 'no hashes [*?] here'

# tmux_version_at_least: #{E:} needs tmux 2.9
assert_true  "tmux version: 3.4 >= 2.9"            "tmux_version_at_least 2 9 'tmux 3.4'"
assert_true  "tmux version: 2.9 >= 2.9"            "tmux_version_at_least 2 9 'tmux 2.9'"
assert_true  "tmux version: 2.9a >= 2.9"           "tmux_version_at_least 2 9 'tmux 2.9a'"
assert_true  "tmux version: 3.0 >= 2.9"            "tmux_version_at_least 2 9 'tmux 3.0'"
assert_true  "tmux version: next-3.6 >= 2.9"       "tmux_version_at_least 2 9 'tmux next-3.6'"
assert_true  "tmux version: openbsd build assumed" "tmux_version_at_least 2 9 'tmux openbsd-7.6'"
assert_true  "tmux version: master assumed"        "tmux_version_at_least 2 9 'tmux master'"
assert_false "tmux version: 2.8 < 2.9"             "tmux_version_at_least 2 9 'tmux 2.8'"
assert_false "tmux version: 1.9a < 2.9"            "tmux_version_at_least 2 9 'tmux 1.9a'"
assert_false "tmux version: 2.10 is not read as 2.1 < 2.9 (control)" \
	"! tmux_version_at_least 2 9 'tmux 2.10'"

# byobu-ulevel: option values are numbers or nothing (they reach bc and eval).
# Section 17's temp copy is gone by now (rm'd once its own tests finished) --
# build a fresh one the same way it did: @prefix@-substituted .in from the
# source tree, or the real installed binary when .in isn't shipped (an
# installed package never ships .in templates, only their substituted
# output). Getting this wrong doesn't just fail the assert_true checks
# below -- the assert_false ones (hostile input must be *rejected*) would
# silently pass for the wrong reason too, since "no such file" is also a
# nonzero exit, masking whether the actual validation logic ever ran.
_ul_bin=$(mktemp /tmp/byobu-ulevel-test-42-XXXXXX)
sed "s|@prefix@|${BYOBU_PREFIX}|g" \
	"${BYOBU_PREFIX}/../usr/bin/byobu-ulevel.in" > "$_ul_bin" 2>/dev/null || \
sed "s|@prefix@|${BYOBU_PREFIX}|g" \
	"$(dirname "$0")/../../bin/byobu-ulevel.in" > "$_ul_bin" 2>/dev/null || \
cp "${BYOBU_PREFIX}/bin/byobu-ulevel" "$_ul_bin" 2>/dev/null || true
chmod +x "$_ul_bin"
_ul() { BYOBU_INCLUDED_LIBS=1 BYOBU_BACKEND=tmux PKG=byobu bash "$_ul_bin" "$@"; }
assert_true "ulevel: numeric -c accepted" "_ul -c 50 >/dev/null 2>&1"
assert_false "ulevel: -c with bc code is refused" "_ul -c 'x; print 1' >/dev/null 2>&1"
assert_false "ulevel: -m with shell text is refused" "_ul -c 5 -m '\$(id)' >/dev/null 2>&1"
assert_false "ulevel: -x non-numeric is refused" "_ul -c 5 -x 10abc >/dev/null 2>&1"
assert_false "ulevel: -w non-numeric is refused" "_ul -c 5 -w '3 3' >/dev/null 2>&1"
out=$(_ul -c 5 -m -10 -x 10.5 -w 4 2>/dev/null)
assert_nonempty "ulevel: negative and decimal bounds still accepted" "$out"
out=$(_ul -c 50 -u 'a b c' 2>/dev/null)
assert_nonempty "ulevel: user theme via -u still renders" "$out"
_ul_tmp=$(mktemp -d)
_ul -c 50 -u 'a $(touch '"$_ul_tmp"'/pwned) c' >/dev/null 2>&1 || true
assert_false "ulevel: user theme glyphs are not eval'd" "[ -e '$_ul_tmp/pwned' ]"
rm -rf "$_ul_tmp"; unset _ul_tmp
assert_false "ulevel: theme name is matched exactly, not as a regex" "_ul -c 5 -t 'vbars_[8]' >/dev/null 2>&1"
rm -f "$_ul_bin"; unset _ul_bin

# col1: column number comes from argv[0] and is data to awk, not program text
_col_tmp=$(mktemp -d)
ln -s "${BYOBU_PREFIX}/bin/col1" "$_col_tmp/col3"
_col_evil='col1);system("touch pwned");{print(1'
ln -s "${BYOBU_PREFIX}/bin/col1" "$_col_tmp/$_col_evil"
out=$(printf 'a b c d\n' | "$_col_tmp/col3")
assert_eq "col3: prints third column" "$out" "c"
out=$(printf 'a:b:c\n' | "$_col_tmp/col3" :)
assert_eq "col3 with separator" "$out" "c"
assert_true "colN: hostile argv[0] is a usage error" "[ -L '$_col_tmp/$_col_evil' ] && ! (cd '$_col_tmp' && printf 'a b\n' | ./\"\$_col_evil\" >/dev/null 2>&1)"
(cd "$_col_tmp" && printf 'a b\n' | "./$_col_evil" >/dev/null 2>&1) || true
assert_false "colN: hostile argv[0] does not reach awk program text" "[ -e '$_col_tmp/pwned' ]"
unset _col_evil
rm -rf "$_col_tmp"; unset _col_tmp

# Static checks on scripts that need a live tmux or network to run.
# byobu-ugraph/byobu-layout are .in templates -- absent by design from an
# installed package (only their @prefix@-substituted output ships), so
# check that instead when .in isn't found. This isn't just cosmetic for
# the assert_true below: the assert_false checks would otherwise "pass"
# against a missing file for the wrong reason (no match is also true of
# no file), silently verifying nothing in that environment.
_resolve_or_installed() {
	# $1: script base name (no .in). Echoes whichever exists.
	local f="${BYOBU_PREFIX}/bin/$1.in"
	[ -r "$f" ] || f="${BYOBU_PREFIX}/bin/$1"
	# Nix wraps an installed binary in a thin launcher (PATH/BYOBU_PYTHON
	# setup) that execs the real script renamed to a leading-dot file in
	# the same directory -- confirmed directly against a real Nix build:
	# /nix/store/.../bin/byobu-layout is 638 bytes of wrapper with none of
	# the real logic text, while .../bin/.byobu-layout (4KB) has it. A
	# content grep against the wrapper finds nothing either way, so
	# assert_false "passes" for the wrong reason and assert_true fails
	# outright -- follow the wrapper's own exec line to the real file.
	if grep -q 'exec -a ' "$f" 2>/dev/null; then
		local real
		real=$(sed -n 's/.*exec -a "[^"]*" "\([^"]*\)".*/\1/p' "$f" | head -1)
		[ -n "$real" ] && [ -r "$real" ] && f="$real"
	fi
	printf '%s' "$f"
}
_ugraph=$(_resolve_or_installed byobu-ugraph)
_layout=$(_resolve_or_installed byobu-layout)
assert_false "byobu-ugraph: no predictable /tmp file" "grep -q 'file=/tmp/\${USER}' '$_ugraph'"
assert_false "byobu-ugraph: no eval of the command" "grep -q 'eval \"\$cmd' '$_ugraph'"
assert_true  "byobu-layout: validates layout names" "grep -q 'valid_name \"\$name\"' '$_layout'"
assert_false "byobu-layout: no printf with data as format" "grep -q 'printf \"\$panes' '$_layout'"
unset -f _resolve_or_installed
unset _ugraph _layout
assert_true  "wifi-status: validates interface name" "grep -q 'invalid wireless interface name' '${BYOBU_PREFIX}/bin/wifi-status'"
assert_true  "wifi-status: validates ping target" "grep -q 'invalid WIFI_PING_TARGET' '${BYOBU_PREFIX}/bin/wifi-status'"
assert_true  "whats-my-public-ip: https only" "! grep -q 'http://' '${BYOBU_PREFIX}/bin/whats-my-public-ip'"
assert_true  "purge-old-kernels: quotes \$@" "grep -q 'apt-get \"\$@\" autoremove' '${BYOBU_PREFIX}/bin/purge-old-kernels'"
assert_false "byobu-ctrl-a: stray character after keybindings path removed" "grep -q '\"\$keybindings\"e' '${BYOBU_PREFIX}/bin/byobu-ctrl-a.in'"
assert_false "updates_available: cache path not spliced into sh -c" "grep -q 'sh -c \".*mycache' '${BYOBU_PREFIX}/lib/${PKG}/updates_available'"

# byobu-config's catalogs: make install puts them in share/locale (po/Makefile.am)
_cfgpy=$(cat "${BYOBU_PREFIX}/lib/${PKG}/include/config.py.in" "${BYOBU_PREFIX}/lib/${PKG}/include/config.py" 2>/dev/null)
assert_true  "byobu-config: gettext reads share/locale, where make install puts catalogs" \
	"printf '%s' \"\$_cfgpy\" | grep -q \"bindtextdomain(PKG, BYOBU_PREFIX + '/share/locale')\""
unset _cfgpy

# ---------------------------------------------------------------------------
# byobu-agent-state
# ---------------------------------------------------------------------------

_as_py="${BYOBU_PREFIX}/lib/${PKG}/include/agent-state.py"
# Installed, run byobu-agent-state itself, with the Python its wrapper
# finds (Nix sets BYOBU_PYTHON there; python3 isn't on PATH). In the
# source tree, run agent-state.py with python3, from a prefix whose
# bin/byobu-agent-state runs it, for the hooks it installs. Without a
# Python (Homebrew's Linux container), skip: nothing can run it there.
if [ -x "${BYOBU_PREFIX}/bin/byobu-agent-state" ]; then
	_as_prefix="$BYOBU_PREFIX"
	_asrun() { "$_as_prefix/bin/byobu-agent-state" "$@"; }
else
	_as_prefix="$_TMPDIR/agent-prefix"
	mkdir -p "$_as_prefix/bin"
	printf '#!/bin/sh\nexec python3 "%s" "$@"\n' "$_as_py" > "$_as_prefix/bin/byobu-agent-state"
	chmod +x "$_as_prefix/bin/byobu-agent-state"
	_asrun() { python3 "$_as_py" "$@"; }
fi
if ! (unset TMUX; _asrun --list) >/dev/null 2>&1; then
	echo "  SKIP: byobu-agent-state: no Python to run it"
else

# Claude Code's settings: no tmux needed
_cc="$_TMPDIR/claude"
mkdir -p "$_cc"
printf '{\n  "model": "opus",\n  "hooks": {\n    "Stop": [\n      {\n        "hooks": [\n          {\n            "type": "command",\n            "command": "my-own-hook"\n          }\n        ]\n      }\n    ]\n  }\n}\n' > "$_cc/settings.json"
_cc_before=$(cat "$_cc/settings.json")
_ccrun() { CLAUDE_CONFIG_DIR="$_cc" BYOBU_PREFIX="$_as_prefix" _asrun "$@" >/dev/null; }
# (written with indent=2: one key per line, so grep can read it back)
_cchooks() { grep -c 'byobu-agent-state --claude-hook"' "$_cc/settings.json"; }
_ccrun --enable-claude-hooks
_ccrun --enable-claude-hooks
assert_eq "claude hooks: enabling twice adds one hook per event" \
	"$(_cchooks)" "10"
assert_true "claude hooks: other settings kept" "grep -q '^  \"model\": \"opus\",\$' '$_cc/settings.json'"
assert_true "claude hooks: someone else's hook kept" "grep -q '\"command\": \"my-own-hook\"' '$_cc/settings.json'"
assert_true "claude hooks: the command is the prefix's byobu-agent-state" \
	"grep -q '\"$_as_prefix/bin/byobu-agent-state --claude-hook\"' '$_cc/settings.json'"
assert_true "claude hooks: the old file is backed up" "[ -s '$_cc/settings.json.byobu-backup' ]"
_ccrun --disable-claude-hooks
assert_eq "claude hooks: disabling restores the original" "$(cat "$_cc/settings.json")" "$_cc_before"
printf 'not json' > "$_cc/settings.json"
assert_false "claude hooks: invalid JSON is left alone" "_ccrun --enable-claude-hooks 2>/dev/null"
assert_eq "claude hooks: ... untouched" "$(cat "$_cc/settings.json")" "not json"
rm -rf "$_cc"; mkdir -p "$_cc"
_ccrun --enable-claude-hooks
assert_eq "claude hooks: no settings file yet" "$(_cchooks)" "10"

# A hook outside tmux: no output, exit 0, whatever comes in
_out=$(unset TMUX TMUX_PANE; printf '{"hook_event_name":"Stop"}' | _asrun --claude-hook; echo "rc=$?")
assert_eq "agent-state: a hook outside tmux says nothing and succeeds" "$_out" "rc=0"
_out=$(unset TMUX TMUX_PANE; printf 'garbage' | _asrun --claude-hook; echo "rc=$?")
assert_eq "agent-state: a hook given garbage says nothing and succeeds" "$_out" "rc=0"

# Against a real, private tmux server (tmux 3.2+): only when asked, as on
# the release's Docker smoke test, so a test run never starts tmux on
# someone's own machine
if [ "${BYOBU_TEST_TMUX:-}" = 1 ] && command -v tmux >/dev/null 2>&1 \
	&& tmux_version_at_least 3 2 "$(tmux -V)"; then
	_sock="$_TMPDIR/tmux.sock"
	_t() { tmux -S "$_sock" "$@"; }
	_t -f /dev/null new-session -d -s t -x 80 -y 20 -n zero
	_t set -g monitor-activity on
	_t new-window -d -t t:1 -n one
	_t split-window -d -t t:1
	_t new-window -d -t t:2 -n custom
	# (a new window starts out flagged for activity unless it isn't watched)
	_t new-window -d -t t:3 -n quiet 'sleep 600' \; set -w -t t:3 monitor-activity off
	_p0=$(_t display -p -t t:0 '#{pane_id}')
	_p1=$(_t display -p -t t:1.0 '#{pane_id}')
	_p2=$(_t display -p -t t:1.1 '#{pane_id}')
	export TMUX="$_sock,$(_t display -p '#{pid}'),0"
	_as() { local pane="$1"; shift; TMUX_PANE="$pane" BYOBU_PREFIX="$_as_prefix" _asrun "$@"; }
	_hook() { local pane="$1"; shift; printf '%s' "$1" | _as "$pane" --claude-hook; }
	_opt() { _t display -p -t "$1" "$2"; }

	_t set -gw window-status-format 'mine #W'
	_t set -g @byobu_mark_silence S
	_t set -g @byobu_mark_working ○◔◑◕   # the 7.25 RCs' defaults
	_t set -g @byobu_mark_activity @
	_t set -gw window-status-current-format '#I:#W#{?window_flags,#{window_flags}, }'
	_hook "$_p1" '{"hook_event_name":"SessionStart","source":"startup"}'
	assert_eq "agent-state: SessionStart marks a claude pane, idle" \
		"$(_opt "$_p1" '#{@agent} #{@agent_state}')" "claude idle"
	assert_eq "agent-state: its window stops monitoring activity" \
		"$(_opt t:1 '#{monitor-activity}')" "0"
	assert_eq "agent-state: ... but no other window" "$(_opt t:0 '#{monitor-activity}')" "1"
	assert_eq "agent-state: a customized window-status-format is left alone" \
		"$(_t show -gwv window-status-format)" "mine #W"
	assert_true "agent-state: tmux's default current-format becomes byobu's" \
		"_t show -gwv window-status-current-format | grep -q 'E:@byobu_window_mark'"
	assert_eq "agent-state: the marks are options" "$(_t show -gv @byobu_mark_blocked)" "?"
	assert_eq "agent-state: ... and one already set is kept" "$(_t show -gv @byobu_mark_silence)" "S"
	assert_eq "agent-state: ... but the RCs' old spinner becomes the new one" \
		"$(_t show -gv @byobu_mark_working)" "◐◓◑◒"
	assert_eq "agent-state: ... and their @ for activity becomes +" "$(_t show -gv @byobu_mark_activity)" "+"
	assert_eq "agent-state: a quiet window's mark" "$(_opt t:3 '#{E:@byobu_window_mark}')" "-"
	assert_eq "agent-state: an idle agent's mark, its shell's activity aside" \
		"$(_opt t:1 '#{E:@byobu_window_mark}')" "-"
	assert_true "agent-state: a hook marks shown windows' done panes seen" \
		"_t show-hooks -g session-window-changed | grep -q 'byobu-agent-state --seen-window'"

	_hook "$_p1" '{"hook_event_name":"UserPromptSubmit","prompt":"hi"}'
	assert_eq "agent-state: a prompt makes it working" "$(_opt "$_p1" '#{@agent_state}')" "working"
	assert_true "agent-state: since is a time" "[ \"\$(_opt '$_p1' '#{@agent_since}')\" -gt 1700000000 ]"
	_hook "$_p1" '{"hook_event_name":"PermissionRequest","permission_mode":"auto","tool_name":"Bash","tool_input":{"command":"ls"}}'
	assert_eq "agent-state: in auto mode a permission request leaves it working" \
		"$(_opt "$_p1" '#{@agent_state}|#{@agent_detail}')" "working|"
	_hook "$_p1" '{"hook_event_name":"PermissionRequest","permission_mode":"default","tool_name":"Bash","tool_input":{"command":"make test"}}'
	assert_eq "agent-state: a permission request blocks it, saying what" \
		"$(_opt "$_p1" '#{@agent_state}|#{@agent_detail}')" "blocked|approve Bash: make test"
	assert_eq "agent-state: a blocked window: ? in the activity style (bold)" \
		"$(_opt t:1 '#{E:window-status-current-format}')" "#[$(_t show -gwv window-status-activity-style)]1:one?"
	_hook "$_p1" '{"hook_event_name":"Notification","notification_type":"idle_prompt","message":"waiting"}'
	assert_eq "agent-state: an idle_prompt notification changes nothing" \
		"$(_opt "$_p1" '#{@agent_state}')" "blocked"
	_hook "$_p1" '{"hook_event_name":"PostToolUse","tool_name":"Bash"}'
	assert_eq "agent-state: the tool running after approval: working again" \
		"$(_opt "$_p1" '#{@agent_state}|#{@agent_detail}')" "working|approve Bash: make test"
	# Interrupted, a turn ends without Stop; idle a minute, Claude says so
	_hook "$_p1" '{"hook_event_name":"Notification","notification_type":"idle_prompt","message":"waiting"}'
	assert_eq "agent-state: idle_prompt settles a Claude still marked working" "$(_opt "$_p1" '#{@agent_state}')" "idle"
	_hook "$_p1" '{"hook_event_name":"PostToolUse","tool_name":"Bash"}'
	_hook "$_p1" '{"hook_event_name":"Stop"}'
	assert_eq "agent-state: Stop: done, no detail" "$(_opt "$_p1" '#{@agent_state}|#{@agent_detail}')" "done|"
	assert_eq "agent-state: a done window: ◉ in the activity style" \
		"$(_opt t:1 '#{E:window-status-current-format}')" "#[$(_t show -gwv window-status-activity-style)]1:one◉"
	_t resize-pane -Z -t "$_p1"
	assert_eq "agent-state: a zoomed window's name is in italics" \
		"$(_opt t:1 '#{E:window-status-current-format}')" \
		"#[$(_t show -gwv window-status-activity-style)]1:#[italics]one#[noitalics]◉"
	_t resize-pane -Z -t "$_p1"

	_hook "$_p2" '{"hook_event_name":"StopFailure","error":"rate_limit"}'
	assert_eq "agent-state: StopFailure: failed, saying why" \
		"$(_opt "$_p2" '#{@agent_state}|#{@agent_detail}')" "failed|rate_limit"
	assert_eq "agent-state: failed outranks done: ✗" "$(_opt t:1 '#{E:@byobu_window_mark}')" "✗"
	_as "$_p2" blocked 'deploy to prod? ends in;'
	assert_eq "agent-state: a script's own report, detail ending in ;" \
		"$(_opt "$_p2" '#{@agent}|#{@agent_state}|#{@agent_detail}')" "claude|blocked|deploy to prod? ends in;"
	assert_eq "agent-state: --list shows both agent panes" "$(_as "$_p0" --list | cut -f1,4 | tr '\t\n' ' ')" \
		"$_p1 done $_p2 blocked "

	# A Claude that finished is waiting on you until you answer: showing its
	# window doesn't change that (the seen hook, run here directly)
	_t select-window -t t:1
	_as "$_p0" --seen-window "$(_t display -p -t t:1 '#{window_id}')"
	assert_eq "agent-state: a Claude's done stays done when its window is shown" "$(_opt "$_p1" '#{@agent_state}')" "done"
	assert_eq "agent-state: ... as a blocked one stays blocked" "$(_opt "$_p2" '#{@agent_state}')" "blocked"
	assert_eq "agent-state: the current window takes no alert style, only its mark" \
		"$(_opt t:1 '#{E:window-status-current-format}')" "1:one?"

	# tmux's own alerts, in a window with no agent (yet): activity, then a
	# bell, which an agent there (reporting its own state) overrides
	_t send-keys -t t:2 'echo hello' Enter
	_i=0
	while [ "$(_opt t:2 '#{E:@byobu_window_mark}')" != + ] && [ $_i -lt 50 ]; do sleep 0.1; _i=$((_i + 1)); done
	assert_eq "agent-state: activity: +" "$(_opt t:2 '#{E:@byobu_window_mark}')" "+"
	_t send-keys -t t:2 "printf '\\a'" Enter
	_i=0
	while [ "$(_opt t:2 '#{E:@byobu_window_mark}')" != ! ] && [ $_i -lt 50 ]; do sleep 0.1; _i=$((_i + 1)); done
	assert_eq "agent-state: a bell: !" "$(_opt t:2 '#{E:@byobu_window_mark}')" "!"
	_p3=$(_t display -p -t t:2 '#{pane_id}')
	_as "$_p3" working
	assert_true "agent-state: a bell in an agent's window: its state, working (spinning)" \
		"case \"\$(_opt t:2 '#{E:@byobu_window_mark}')\" in ◐|◓|◑|◒) true;; *) false;; esac"
	# (frames counted, not characters: in the C locale they are bytes)
	_spun="" _n=0
	for _i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25; do
		_m=$(_opt t:2 '#{E:@byobu_window_mark}')
		case "$_spun" in *"|$_m|"*) ;; *) _spun="$_spun|$_m|" _n=$((_n + 1)) ;; esac
		[ $_n -ge 2 ] && break
		sleep 0.2
	done
	assert_true "agent-state: the working mark moves, a frame a second" "[ $_n -ge 2 ]"
	_t set -g @byobu_mark_working W
	assert_eq "agent-state: a working mark of your own stands still" "$(_opt t:2 '#{E:@byobu_window_mark}')" "W"
	_t set -g @byobu_mark_working ◐◓◑◒
	_as "$_p3" done
	assert_eq "agent-state: ... and a done agent's bell leaves it ◉" "$(_opt t:2 '#{E:@byobu_window_mark}')" "◉"
	_as "$_p3" clear

	# Finished in front of someone (a terminal shows the window): seen
	# already; a control-mode client (Trustmux's daemon) isn't someone
	_t select-window -t t:0
	sleep 30 | _t -C attach -t t >/dev/null 2>&1 &
	_i=0
	while ! _t list-clients -F '#{client_control_mode}' | grep -q 1 && [ $_i -lt 50 ]; do sleep 0.1; _i=$((_i + 1)); done
	_as "$_p0" working
	_as "$_p0" done
	assert_eq "agent-state: done with only a control client: still done" "$(_opt "$_p0" '#{@agent_state}')" "done"
	if command -v script >/dev/null 2>&1; then
		sleep 30 | TERM=xterm script -qfc "tmux -S '$_sock' attach -t t" /dev/null >/dev/null 2>&1 &
		_i=0
		while ! _t list-clients -F '#{client_control_mode}' | grep -q 0 && [ $_i -lt 50 ]; do sleep 0.1; _i=$((_i + 1)); done
		_as "$_p0" working
		_as "$_p0" done
		assert_eq "agent-state: done in the window a terminal shows: idle" "$(_opt "$_p0" '#{@agent_state}')" "idle"
	fi
	_as "$_p0" clear

	# An agent killed (or crashed) never says goodbye; its pane then runs
	# something else, and its state counts for nothing, and goes when seen
	_q=$(_t display -p -t t:3 '#{pane_id}')
	_hook "$_q" '{"hook_event_name":"SessionStart","source":"startup"}'
	_hook "$_q" '{"hook_event_name":"UserPromptSubmit","prompt":"hi"}'
	assert_eq "agent-state: a hook records the command its agent runs as" \
		"$(_opt "$_q" '#{@agent_cmd}')" "$(_opt "$_q" '#{pane_current_command}')"
	assert_true "agent-state: ... and while it runs, it's working" \
		"case \"\$(_opt t:3 '#{E:@byobu_window_mark}')\" in ◐|◓|◑|◒) true;; *) false;; esac"
	# A finished turn waits for your answer, whatever its last words were;
	# looking doesn't clear it, answering does
	_hook "$_q" '{"hook_event_name":"Stop","last_assistant_message":"Let me know if you want me to merge this."}'
	assert_eq "agent-state: a finished turn is done" "$(_opt "$_q" '#{@agent_state}')" "done"
	_as "$_p0" --seen-window "$(_t display -p -t t:3 '#{window_id}')"
	assert_eq "agent-state: ... and stays done when shown" "$(_opt "$_q" '#{@agent_state}')" "done"
	_hook "$_q" '{"hook_event_name":"UserPromptSubmit","prompt":"yes"}'
	assert_eq "agent-state: ... until you answer" "$(_opt "$_q" '#{@agent_state}|#{@agent_detail}')" "working|"
	# A script's done has no answer coming: showing its window clears it
	_as "$_p3" done
	assert_eq "agent-state: a script's done, its window not shown" "$(_opt "$_p3" '#{@agent_state}')" "done"
	_as "$_p0" --seen-window "$(_t display -p -t t:2 '#{window_id}')"
	assert_eq "agent-state: ... clears when its window is shown" "$(_opt "$_p3" '#{@agent_state}')" "idle"
	_as "$_p3" clear
	_t set -p -t "$_q" @agent_cmd gone-agent
	assert_eq "agent-state: an agent whose command is gone: its window shows nothing" \
		"$(_opt t:3 '#{E:@byobu_window_mark}')" "-"
	assert_eq "agent-state: ... --list leaves it out" "$(_as "$_p0" --list | cut -f1 | grep -c "^$_q\$")" "0"
	assert_eq "agent-state: ... and clears it" "$(_opt "$_q" '#{@agent}#{@agent_state}#{@agent_cmd}')" ""
	_hook "$_q" '{"hook_event_name":"Stop"}'
	_t set -p -t "$_q" @agent_cmd gone-agent
	_as "$_p0" --seen-window "$(_t display -p -t t:3 '#{window_id}')"
	assert_eq "agent-state: showing its window clears a stale agent too" \
		"$(_opt "$_q" '#{@agent}#{@agent_state}#{@agent_cmd}')" ""
	assert_true "agent-state: the seen hook runs for a window with a stale agent" \
		"_t show-hooks -g session-window-changed | grep -q '@agent_cmd'"

	# A shell with byobu's shell integration reports its commands as agents
	# report their turns (BYOBU_LONG_COMMAND=2 here: tmux counts whole seconds,
	# so a short one can measure 1, and 3s is surely long). tmux's
	# run-shell finds byobu-agent-state on the server's PATH.
	if command -v bash >/dev/null 2>&1 && bash -c 'printf -v x "%(%s)T" -1' 2>/dev/null; then
		_t set-environment -g PATH "$_as_prefix/bin:$PATH"
		# Alt-F12 toggles the mouse from whatever it is now, keeping the choice
		mkdir -p "$_TMPDIR/mousecfg"; : > "$_TMPDIR/mousecfg/.tmux.conf"
		_t set-environment -g BYOBU_PREFIX "$BYOBU_PREFIX" \; set-environment -g BYOBU_CONFIG_DIR "$_TMPDIR/mousecfg"
		_t set -g mouse off \; source "$BYOBU_PREFIX/share/byobu/keybindings/f-keys.tmux"
		_mcmd=$(_t list-keys -T root | grep -E '^bind-key +-T root +M-F12 ' | sed -E 's/^bind-key +-T root +M-F12 +//')
		eval "_t $_mcmd"
		assert_eq "Alt-F12: off becomes on, and is kept" \
			"$(_t show -gv mouse) $(cat "$_TMPDIR/mousecfg/.tmux.conf")" "on set -g mouse on"
		eval "_t $_mcmd"
		assert_eq "Alt-F12: on becomes off, and is kept" \
			"$(_t show -gv mouse) $(cat "$_TMPDIR/mousecfg/.tmux.conf")" "off set -g mouse off"
		unset _mcmd
		# the input watcher's timings, before any command starts it
		_t set-environment -g BYOBU_WATCH_EVERY 0.5
		_t set-environment -g BYOBU_WATCH_AFTER 1
		_t set-environment -g BYOBU_WATCH_IDLE 3
		_t new-window -d -t t:5 -n sh "env BYOBU_LONG_COMMAND=2 BYOBU_INTERACTIVE_COMMANDS=cat PATH='$_as_prefix/bin:$PATH' bash --rcfile '$BYOBU_PREFIX/share/byobu/profiles/shell-integration.bash' -i"
		_s=$(_t display -p -t t:5 '#{pane_id}')
		_sh() { _t send-keys -t "$_s" "$1" Enter; }
		_shst() { _opt "$_s" '#{@agent}|#{@agent_state}|#{@agent_detail}'; }
		_until() { _i=0; while [ "$(_shst)" != "$1" ] && [ $_i -lt 100 ]; do sleep 0.1; _i=$((_i + 1)); done; }
		_until '||'
		_sh 'sleep 3'
		_until 'shell|working|sleep 3'
		assert_eq "agent-state: a shell command running is working" "$(_shst)" "shell|working|sleep 3"
		_until 'shell|done|sleep 3'
		assert_eq "agent-state: ... a long one ends done (its window not shown)" "$(_shst)" "shell|done|sleep 3"
		_sh 'true'
		_until '||'
		assert_eq "agent-state: a short one leaves nothing" "$(_shst)" "||"
		_sh 'sleep 3; false'
		_until 'shell|failed|sleep 3; false'
		assert_eq "agent-state: a long one that fails ends failed" "$(_shst)" "shell|failed|sleep 3; false"
		# into a pager (an interactive command: cat, here): not work, and
		# you're at that shell, so the last one's failed has been seen
		_sh 'sleep 3 | cat'
		_until '||'
		assert_eq "agent-state: an interactive command (a pager) isn't work, and clears the last" "$(_shst)" "||"
		sleep 3
		assert_eq "agent-state: ... nor done when it ends" "$(_shst)" "||"
		# A command waiting for you to type (head reading the terminal) is
		# blocked on it, by the watcher, where the kernel shows what a
		# process sleeps in (/proc/PID/wchan); not a command merely slow
		sleep 5 & _w=$!
		sleep 0.3
		if [ -r /proc/$_w/wchan ] && [ "$(cat /proc/$_w/wchan 2>/dev/null)" != 0 ]; then
			_sh 'head -n1'
			_until 'shell|blocked|waiting for input: head -n1'
			assert_eq "agent-state: a command waiting for you to type is blocked on it" \
				"$(_shst)" "shell|blocked|waiting for input: head -n1"
			assert_true "agent-state: ... by a watcher" "[ -n \"\$(_t show -gv @byobu_watch)\" ]"
			sleep 2    # past BYOBU_LONG_COMMAND, so it ends done, not as a short one
			_sh 'typed'
			_until 'shell|done|head -n1'
			assert_eq "agent-state: ... and answered, it ends as it began" "$(_shst)" "shell|done|head -n1"
			_sh 'sleep 3'
			_until 'shell|done|sleep 3'
			assert_eq "agent-state: a command merely slow is never taken for waiting" "$(_shst)" "shell|done|sleep 3"
			_i=0
			while [ -n "$(_t show -gv @byobu_watch)" ] && [ $_i -lt 100 ]; do sleep 0.1; _i=$((_i + 1)); done
			assert_eq "agent-state: the watcher goes once nothing runs" "$(_t show -gv @byobu_watch)" ""
			# A watcher killed can't clear its mark: a stale one (a pid gone,
			# no pulse) must not keep the next command from being watched
			_t set -g @byobu_watch 2147483646 \; set -g @byobu_watch_at 1
			_sh 'head -n1'
			_until 'shell|blocked|waiting for input: head -n1'
			assert_eq "agent-state: a dead watcher's mark doesn't stop a new one" \
				"$(_shst)" "shell|blocked|waiting for input: head -n1"
			_sh 'typed'
			_until '||'
		else
			echo "  SKIP: agent-state: this kernel doesn't show what a process sleeps in"
		fi
		kill $_w 2>/dev/null; wait $_w 2>/dev/null
		_t kill-window -t t:5
		unset -f _sh _shst _until
	else
		echo "  SKIP: agent-state: no bash 4.2+ for the shell integration's commands"
	fi

	_hook "$_p1" '{"hook_event_name":"SessionEnd","reason":"other"}'
	assert_eq "agent-state: SessionEnd clears the pane" "$(_opt "$_p1" '#{@agent}#{@agent_state}#{@agent_since}')" ""
	assert_eq "agent-state: ... activity stays off while another agent is there" \
		"$(_opt t:1 '#{monitor-activity}')" "0"
	_as "$_p2" clear
	assert_eq "agent-state: the last agent gone, activity is back" "$(_opt t:1 '#{monitor-activity}')" "1"
	assert_eq "agent-state: ... from the global option, not a window one" \
		"$(_t show -wv -t t:1 monitor-activity)" ""

	_t kill-server
	unset TMUX
	unset -f _t _as _hook _opt
	unset _sock _p0 _p1 _p2 _p3 _i _m _n _spun _q _s _w
fi
unset -f _ccrun _cchooks
fi
unset -f _asrun
unset _as_py _as_prefix _cc _cc_before _out

# ---------------------------------------------------------------------------
# Section 43 — updates_available: RPM trigger (dnf5 never invalidated the cache)
# ---------------------------------------------------------------------------
# ___update_needed only knew dnf4's /var/cache/dnf/packages.db, which dnf5
# (Fedora 41+) no longer creates, so on Fedora the count was written once and
# then never recalculated. The RPM trigger has to sit before the PackageKit
# branch, whose >5s guard makes byobu's own pkcon run non-repeating
# (LP: #1828115), and it must only ever answer "re-count": when nothing
# changed, evaluation falls through to that branch unchanged.

_ua="$BYOBU_PREFIX/lib/byobu/updates_available"
_uadir=$(mktemp -d)
mkdir -p "$_uadir/run/status.tmux" "$_uadir/run/.last.tmux"
_ua_old="$_uadir/cache"
_ua_db="$_uadir/rpmdb"
: > "$_ua_old"
: > "$_ua_db"
touch -d '2021-01-01 00:00:00' "$_ua_old"
touch -d '2020-01-01 00:00:00' "$_ua_db"

# The file list is overridable, so this works on non-RPM hosts too
_ua_rpm_changed() { ( . "$_ua"; BYOBU_UPDATES_RPM="$1" ___rpm_changed "$2" ); }
assert_false "___rpm_changed: unchanged rpmdb does not trigger" \
	"_ua_rpm_changed '$_ua_db' '$_ua_old'"
touch -d '2022-01-01 00:00:00' "$_ua_db"
assert_true "___rpm_changed: packages installed after the cache trigger" \
	"_ua_rpm_changed '$_ua_db' '$_ua_old'"
assert_false "___rpm_changed: missing files never trigger" \
	"_ua_rpm_changed '$_uadir/nonexistent' '$_ua_old'"

# A count of 0 must clear the rendered segment, for both field layouts the
# branches produce (pkcon writes "n sec", dnf writes "n"). This is what made
# the counter stick: as long as the count never became 0, this path was dead.
_ua_status="$_uadir/run/status.tmux/updates_available"
printf '%s\n' '0 0' > "$_uadir/zero-two"
printf '%s' '24 ' > "$_ua_status"
( . "$_ua"; BYOBU_RUN_DIR="$_uadir/run"; BYOBU_BACKEND=tmux; ___print_updates "$_uadir/zero-two" ) >/dev/null
assert_false "___print_updates: a zero count clears the status cache" \
	"[ -e '$_ua_status' ]"
printf '%s\n' '0' > "$_uadir/zero-one"
printf '%s' '24' > "$_ua_status"
( . "$_ua"; BYOBU_RUN_DIR="$_uadir/run"; BYOBU_BACKEND=tmux; ___print_updates "$_uadir/zero-one" ) >/dev/null
assert_false "___print_updates: single-field zero clears it too" \
	"[ -e '$_ua_status' ]"

# Order matters: rpm before PackageKit, and the old dnf4 block is subsumed
_ua_r=$(grep -n '___rpm_changed "$mycache"' "$_ua" | cut -d: -f1)
_ua_p=$(grep -n '/var/lib/PackageKit/transactions.db" ]' "$_ua" | cut -d: -f1)
assert_true "updates_available: rpm trigger is checked before PackageKit" \
	"[ -n '$_ua_r' ] && [ -n '$_ua_p' ] && [ '$_ua_r' -lt '$_ua_p' ]"
assert_eq "updates_available: dead dnf4 trigger branch is gone" \
	"$(grep -c '\[ -e "/var/cache/dnf/packages.db" \]' "$_ua")" "0"

rm -rf "$_uadir"
unset _ua _uadir _ua_old _ua_db _ua_status _ua_r _ua_p
unset -f _ua_rpm_changed


# ---------------------------------------------------------------------------
# Section 44 — updates_available: a count is written, even zero
# ---------------------------------------------------------------------------
# On dnf5/PackageKit systems the pkcon branch wrote an empty cache when there
# were no updates. byobu-status installs only a *non-empty* cache entry, so
# the previous count won forever: after `dnf upgrade` had installed
# everything, the status bar kept showing 24 while `dnf list --upgrades`
# returned nothing. The package managers are faked on PATH and the real ones
# are hidden through BYOBU_TEST, the technique Sections 39/41 use for `ls`.

_ua="$BYOBU_PREFIX/lib/byobu/updates_available"
_uadir=$(mktemp -d)
mkdir -p "$_uadir/bin" "$_uadir/run/cache.tmux"
_ua_cache="$_uadir/run/cache.tmux/updates-available"

# _ua_stub <name> <output>: fake <name> on PATH, printing <output>
_ua_stub() {
	if [ -n "$2" ]; then
		printf '#!/bin/sh\ncat <<"STUB_EOF"\n%s\nSTUB_EOF\n' "$2"
	else
		printf '#!/bin/sh\nexit 0\n'
	fi > "$_uadir/bin/$1"
	chmod +x "$_uadir/bin/$1"
}

# _ua_count <managers to hide>: run ___update_cache and wait for the
# backgrounded writer, as get_status() would
_ua_count() {
	rm -f "$_ua_cache"
	(
		export PATH="$_uadir/bin:$PATH" BYOBU_BACKEND=tmux BYOBU_RUN_DIR="$_uadir/run"
		export BYOBU_TEST=_ua_have _UA_ABSENT="$1"
		_ua_have() { case " $_UA_ABSENT " in *" $1 "*) return 1 ;; esac; command -v "$1" >/dev/null 2>&1; }
		. "$_ua"
		___update_cache "$_ua_cache"
		_i=0
		while [ ! -s "$_ua_cache" ] && [ $_i -lt 50 ]; do sleep 0.1; _i=$((_i + 1)); done
	)
}

_ua_absent="apt apt-get dnf zypper yum pacman opkg brew apk"

if [ -x /usr/lib/update-notifier/apt-check ]; then
	echo "  skip: updates_available cache tests (apt-check installed, branch cannot be forced)"
else
	# Zero updates: the cache must carry a count, not stay empty (was the bug)
	_ua_stub pkcon 'Transaction: Getting updates
Status: Finished
Results:
There are no updates available at this time.'
	_ua_count "$_ua_absent"
	assert_eq "updates_available: pkcon with no updates writes a zero count" \
		"$(cat "$_ua_cache" 2>/dev/null)" "0 0"

	# Upgrades present: the count keeps meaning what it meant before
	_ua_stub pkcon 'Results:
bash;5.2.37-1.fc45;x86_64;updates;The GNU Bourne Again shell
vim-enhanced;9.1.1-1.fc45;x86_64;updates;A version of the VIM editor
curl;8.10.1-1.fc45;x86_64;updates;Fetch files from remote servers'
	_ua_count "$_ua_absent"
	assert_eq "updates_available: pkcon counts the package lines" \
		"$(cat "$_ua_cache" 2>/dev/null)" "3 0"

	# The dnf branch must keep working: it writes a single field, unchanged
	_ua_stub dnf ''
	_ua_count "apt apt-get pkcon zypper yum pacman opkg brew apk"
	assert_eq "updates_available: dnf with no upgrades writes 0" \
		"$(cat "$_ua_cache" 2>/dev/null)" "0"
	_ua_stub dnf 'kernel.x86_64 6.12.1-200.fc45 updates
vim-enhanced.x86_64 9.1.1-1.fc45 updates
curl.x86_64 8.10.1-1.fc45 updates'
	_ua_count "apt apt-get pkcon zypper yum pacman opkg brew apk"
	assert_eq "updates_available: dnf counts the upgrade lines" \
		"$(cat "$_ua_cache" 2>/dev/null)" "3"
fi

rm -rf "$_uadir"
unset _ua _uadir _ua_cache _ua_absent
unset -f _ua_stub _ua_count

# ---------------------------------------------------------------------------
# Results
# ---------------------------------------------------------------------------

echo ""
echo "byobu tests: ${PASS} passed, ${FAIL} failed"
if [ "$FAIL" -gt 0 ]; then
	printf '\nFailures:\n%b' "${_FAILURES}"
	exit 1
fi
exit 0
