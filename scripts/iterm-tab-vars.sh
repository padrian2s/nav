#!/bin/bash
# Sends this Claude session's context and plan usage to its iTerm2 tab as user variables,
# for the tab's rich lines (Settings → Profiles → … → tab lines):
#   \(user.ccLine)   "ctx 21% · 5h 9% (2h13m) · 7d 47% (3d4h)"
#   \(user.ccPath)   the project folder, "~/personal/nav"
#   \(user.ccCtx)  \(user.cc5h)  \(user.cc7d)  \(user.ccModel)   one value each
# Reads the statusLine JSON on stdin. Called from the statusline scripts of every account.
# Writes to the terminal only when a value changed.

[ -n "$ITERM_SESSION_ID" ] || [ "$TERM_PROGRAM" = "iTerm.app" ] || exit 0
input=$(cat)

IFS='|' read -r ctx h5 h5r d7 d7r model dir < <(echo "$input" | jq -r '[
    (.context_window.used_percentage // ""), (.rate_limits.five_hour.used_percentage // ""),
    (.rate_limits.five_hour.resets_at // ""), (.rate_limits.seven_day.used_percentage // ""),
    (.rate_limits.seven_day.resets_at // ""), (.model.display_name // ""),
    (.workspace.project_dir // .workspace.current_dir // .cwd // "")
  ] | map(tostring) | join("|")' 2>/dev/null)

pct() { [ -n "$1" ] && printf '%.0f%%' "$1" 2>/dev/null; }
now=$(date +%s)
left() {   # resets_at (epoch seconds) -> "2h13m" / "3d4h"
    [ -n "$1" ] || return
    local s=$(( ${1%.*} - now ))
    [ "$s" -gt 0 ] || return
    if [ "$s" -ge 86400 ]; then printf '%dd%dh' $((s / 86400)) $(((s % 86400) / 3600))
    else printf '%dh%02dm' $((s / 3600)) $(((s % 3600) / 60)); fi
}

c=$(pct "$ctx"); f=$(pct "$h5"); w=$(pct "$d7")
fl=$(left "$h5r"); wl=$(left "$d7r")
parts=()
[ -n "$c" ] && parts+=("ctx $c")
[ -n "$f" ] && parts+=("5h $f${fl:+ ($fl)}")
[ -n "$w" ] && parts+=("7d $w${wl:+ ($wl)}")
line=""
for p in "${parts[@]}"; do line+="${line:+ · }$p"; done

dir=${dir/#$HOME/\~}

[ -n "$CC_TABVARS_DEBUG" ] && { echo "$dir | $line"; exit 0; }

# The terminal: the first process up the chain that has one, from the statusline's parent (claude);
# this script runs in the background and its own parents may be gone already.
pid=${CC_FROM:-$$}; tty=""
for _ in 1 2 3 4 5; do
    t=$(ps -o tty= -p "$pid" 2>/dev/null | tr -d ' ')
    if [ -n "$t" ] && [ "$t" != "??" ]; then tty=$t; break; fi
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    [ -n "$pid" ] && [ "$pid" -gt 1 ] || break
done
[ -n "$tty" ] && [ -w "/dev/$tty" ] || exit 0

state="$line|$c|$f|$w|$model|$dir"
cache="${TMPDIR:-/tmp}/cc-tabvars-$tty"
[ "$(cat "$cache" 2>/dev/null)" = "$state" ] && exit 0
printf '%s' "$state" > "$cache"

out=""
set_var() { out+=$(printf '\033]1337;SetUserVar=%s=%s\007' "$1" "$(printf '%s' "$2" | base64 | tr -d '\n')"); }
set_var ccLine "$line"
set_var ccCtx "$c"
set_var cc5h "$f"
set_var cc7d "$w"
set_var ccModel "$model"
set_var ccPath "$dir"
printf '%s' "$out" > "/dev/$tty"
