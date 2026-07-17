#!/bin/bash
# Fully uninstalls MacAlive, in the one order that cannot strand your Mac.
#
# ============================================================================
# WHY THE ORDER MATTERS -- read this before editing anything below.
# ============================================================================
#
# /etc/sudoers.d/macalive is the ONLY channel through which anything can run
# `pmset -a disablesleep 0` without a password. If that rule is removed while
# the SleepDisabled flag is still set, NOTHING can clear it -- not MacAlive,
# not a relaunch's recoverIfNeeded(), not this script -- and the Mac cannot
# sleep AT ALL (lid close, Apple menu, critical battery, nothing) until it is
# rebooted.
#
# So: quit the app, clear the flag THROUGH the rule while the rule still
# exists, VERIFY the flag reads 0, and only then remove the rule. If the flag
# cannot be cleared, this script removes nothing and says why. Refusing is the
# correct outcome; a half-uninstall that strands the machine is not.
#
# What this script deliberately does NOT do:
#   - It never `kill -9`s MacAlive. SIGKILL skips the cleanup that clears the
#     flag and deletes the recovery marker, which is the exact stranding this
#     script exists to prevent. If the app will not quit, that is an abort.
#   - It cannot remove the login item. SMAppService state lives in a private
#     macOS database with no supported command-line interface (`sfltool
#     resetbtm` would reset EVERY app's login item on the machine, so it is
#     not an option). Only MacAlive itself can unregister cleanly, via
#     Settings. This script prints instructions and reports it as NOT checked
#     -- it does not pretend otherwise.
#   - It keeps agents.json unless you pass --purge-config. That file is yours,
#     not the app's.

set -euo pipefail

readonly RULE=/etc/sudoers.d/macalive
readonly SUPPORT_DIR="$HOME/Library/Application Support/MacAlive"
readonly MARKER="$SUPPORT_DIR/override.json"
readonly CONFIG="$SUPPORT_DIR/agents.json"
readonly BUNDLE_ID=com.macalive.app
readonly PROC_PATTERN='/MacAlive\.app/Contents/MacOS/MacAlive$'

DRY_RUN=0
ASSUME_YES=0
PURGE_CONFIG=0
INCLUDE_DEV_BUILD=0
EXPLICIT_APPS=()

usage() {
    cat <<EOF
Usage: ./Scripts/uninstall.sh [options]

Removes MacAlive: the sudoers rule, the recovery marker, and the app bundle.
Clears the SleepDisabled flag first, and refuses to proceed if it cannot.

Options:
  --app PATH           Also remove this bundle (repeatable).
  --include-dev-build  Also delete a .build/MacAlive.app. Default: report only
                       -- it is a build artifact that build.sh recreates.
  --purge-config       Also delete agents.json (your agent allowlist).
                       Default: keep it.
  -y, --yes            Do not prompt.
  -n, --dry-run        Print what would happen; change nothing.
  -h, --help           This text.
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --app) EXPLICIT_APPS+=("${2:?--app needs a path}"); shift 2 ;;
        --include-dev-build) INCLUDE_DEV_BUILD=1; shift ;;
        --purge-config) PURGE_CONFIG=1; shift ;;
        -y|--yes) ASSUME_YES=1; shift ;;
        -n|--dry-run) DRY_RUN=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "error: unknown option: $1" >&2; usage >&2; exit 1 ;;
    esac
done

# --- Guard 0: never as root ------------------------------------------------
# Under `sudo ./uninstall.sh`, $HOME is root's home, so the marker and config
# paths resolve to the wrong place entirely, and $USER is wrong -- while the
# sudoers rule names the user who INSTALLED it. This script asks for sudo
# itself, at the two moments it genuinely needs it.
if [[ $EUID -eq 0 ]]; then
    echo "error: do not run this with sudo." >&2
    echo >&2
    echo "It must run as the user who installed MacAlive: the sudoers rule names" >&2
    echo "that user, and the marker and config live in that user's home directory." >&2
    echo "Run it plainly -- it will ask for your password when it needs to." >&2
    exit 1
fi

say() { echo "$@"; }
would() { if (( DRY_RUN )); then echo "would: $@"; return 0; fi; return 1; }

# --- The flag reader: 1 | 0 | unknown --------------------------------------
# Deliberately tri-state. If neither reader names the key, this says "unknown"
# rather than guessing 0 -- because a wrong guess of 0 is what would authorise
# removing the rule and stranding the machine.
#
# The key is known to be present and readable when the flag is SET (verified:
# ioreg says "Yes", pmset -g says "1"). What it reports on a machine where the
# flag has never been set this boot has NOT been observed -- the project's own
# ledger records both `= 0` and `empty` as proof of a clean machine, which
# fits the key being absent until first set. Hence `unknown`, and hence
# ensure_sleep_enabled() clears FIRST and reads AFTER: a confirmed-successful
# clear makes an unknown reading tolerable.
read_sleep_disabled() {
    local v
    v="$(/usr/sbin/ioreg -r -c IOPMrootDomain -d 1 2>/dev/null \
         | /usr/bin/awk -F'= ' '/"SleepDisabled"/ {print $2; exit}')" || true
    case "$v" in
        Yes) echo 1; return 0 ;;
        No)  echo 0; return 0 ;;
    esac
    v="$(/usr/bin/pmset -g 2>/dev/null \
         | /usr/bin/awk '/SleepDisabled/ {print $2; exit}')" || true
    case "$v" in
        1) echo 1; return 0 ;;
        0) echo 0; return 0 ;;
    esac
    echo unknown
}

running_pids() { /usr/bin/pgrep -f "$PROC_PATTERN" || true; }

bundle_for_pid() {
    local pid="$1" exe
    exe="$(/bin/ps -o comm= -p "$pid" 2>/dev/null)" || return 0
    [[ "$exe" == *"/MacAlive.app/Contents/MacOS/MacAlive" ]] || return 0
    echo "${exe%/Contents/MacOS/MacAlive}"
}

# --- Step 2: survey --------------------------------------------------------
say "==> Current state"
state_now="$(read_sleep_disabled)"
say "    SleepDisabled:  $state_now"
say "    sudoers rule:   $([[ -e $RULE ]] && echo present || echo absent)"
say "    marker:         $([[ -e $MARKER ]] && echo present || echo absent)"
say "    agents.json:    $([[ -e $CONFIG ]] && echo present || echo absent)"

pids="$(running_pids)"
if [[ -n "$pids" ]]; then
    say "    running:        $(echo "$pids" | tr '\n' ' ')"
else
    say "    running:        no"
fi

# Candidate bundles: the standard locations, whatever is running, and anything
# named explicitly.
candidates=()
for p in "/Applications/MacAlive.app" "$HOME/Applications/MacAlive.app"; do
    [[ -d "$p" ]] && candidates+=("$p")
done
for pid in $pids; do
    b="$(bundle_for_pid "$pid")"
    [[ -n "$b" && -d "$b" ]] && candidates+=("$b")
done
for a in ${EXPLICIT_APPS+"${EXPLICIT_APPS[@]}"}; do
    candidates+=("$a")
done
# de-duplicate
if (( ${#candidates[@]} )); then
    IFS=$'\n' read -r -d '' -a candidates < <(printf '%s\n' "${candidates[@]}" | sort -u && printf '\0')
fi

# --- Step 10 (early warning): the login item --------------------------------
# Printed BEFORE the bundle is deleted, because once it is gone the clean
# route -- Settings -> Launch at Login -> off -- is gone with it.
say
say "==> Login item (this script cannot touch it)"
say "    MacAlive registers via SMAppService, whose state lives in a private"
say "    macOS database with no supported command-line interface. Only the app"
say "    itself can unregister cleanly."
say "    If you ever enabled Launch at Login, turn it off NOW, before this"
say "    script deletes the bundle:"
say "        MacAlive -> Settings -> Launch at Login -> off"
say "    or afterwards in:"
say "        System Settings -> General -> Login Items & Extensions"

if (( ! ASSUME_YES && ! DRY_RUN )); then
    say
    read -r -p "Continue with uninstall? [y/N] " reply
    [[ "$reply" == [yY] ]] || { say "Nothing done."; exit 0; }
fi

# --- Step 3: quit the app --------------------------------------------------
if [[ -n "$pids" ]]; then
    say
    say "==> Quitting MacAlive (SIGTERM -- its own cleanup clears the flag)"
    if ! would "kill -TERM $(echo "$pids" | tr '\n' ' ')"; then
        for pid in $pids; do kill -TERM "$pid" 2>/dev/null || true; done
        for _ in $(seq 1 20); do
            [[ -z "$(running_pids)" ]] && break
            sleep 0.5
        done
        if [[ -n "$(running_pids)" ]]; then
            cat >&2 <<EOF

error: MacAlive did not quit within 10s (pid $(running_pids | tr '\n' ' ')).

Nothing has been removed. Quit it from its menu bar icon, then re-run.

This script will not force-kill it: SIGKILL skips the cleanup that clears
SleepDisabled and deletes the recovery marker -- exactly the stranding this
script exists to avoid.
EOF
            exit 1
        fi
        say "    quit."
    fi
fi

# --- Steps 4+5: clear the flag, THEN verify --------------------------------
# The whole safety of this script is this function returning honestly.
ensure_sleep_enabled() {
    local state cleared=0
    state="$(read_sleep_disabled)"
    [[ "$state" == 0 ]] && return 0

    # Passwordless ONLY because the rule still exists at this point. This argv
    # must match /etc/sudoers.d/macalive byte-for-byte -- absolute
    # /usr/bin/pmset, "-a", "disablesleep", "0". Any deviation and sudo asks
    # for a password instead of matching the rule.
    if [[ -e "$RULE" ]]; then
        if sudo -n /usr/bin/pmset -a disablesleep 0 >/dev/null 2>&1; then
            cleared=1
        fi
    fi
    if (( cleared == 0 )); then
        say "    (no passwordless clear available -- asking for your password)"
        if sudo /usr/bin/pmset -a disablesleep 0; then cleared=1; fi
    fi

    state="$(read_sleep_disabled)"
    [[ "$state" == 0 ]] && return 0
    if [[ "$state" == unknown ]] && (( cleared == 1 )); then
        say "    note: the clear command succeeded, but neither ioreg nor pmset"
        say "          reports a SleepDisabled key to confirm it. Treating the"
        say "          confirmed-successful command as authoritative."
        return 0
    fi
    return 1
}

say
say "==> Clearing SleepDisabled (while the rule still exists)"
if (( DRY_RUN )); then
    if [[ "$state_now" == 0 ]]; then
        say "would: nothing -- already 0"
    else
        say "would: sudo -n /usr/bin/pmset -a disablesleep 0, then verify it reads 0"
        say "would: ABORT here, removing nothing, if it could not be cleared"
    fi
elif ! ensure_sleep_enabled; then
    cat >&2 <<EOF

error: REFUSING to remove $RULE.

Your Mac's SleepDisabled flag is still set, and this script could not clear it.
That flag is what stops the machine sleeping on a lid close -- and the rule at
$RULE is the only thing that can turn it back off without a
password. Removing the rule now would leave your Mac unable to sleep at all --
lid close, Apple menu, critical battery, nothing -- until a reboot.

Nothing has been removed. Your options:

  1. Clear it by hand, as an admin user:
         sudo /usr/bin/pmset -a disablesleep 0
     then re-run this script.

  2. Reboot. SleepDisabled is kernel state and resets to 0 on boot. Then
     re-run this script with MacAlive not running.
EOF
    exit 1
else
    say "    SleepDisabled is 0."
fi

# --- Step 6: remove the rule -----------------------------------------------
# Literal path, never a glob: /etc/sudoers.d/ holds other applications' rules.
if [[ -e "$RULE" ]]; then
    say
    say "==> Removing $RULE"
    if ! would "sudo /bin/rm -f $RULE"; then
        sudo /bin/rm -f "$RULE"
        if [[ -e "$RULE" ]]; then
            echo "error: $RULE still exists after rm." >&2
            exit 1
        fi
        say "    removed."
    fi
fi

# --- Step 7: the marker ----------------------------------------------------
# Safe now, and only now, that the flag is confirmed 0. An orphaned marker with
# the rule gone is what makes a future recoverIfNeeded() report a permanent
# false ".stranded" for a Mac that can sleep perfectly well.
if [[ -e "$MARKER" ]]; then
    say
    say "==> Removing the recovery marker"
    would "rm -f $MARKER" || { rm -f "$MARKER"; say "    removed."; }
fi

# --- Step 8: agents.json (yours, not ours) ---------------------------------
if [[ -e "$CONFIG" ]]; then
    say
    if (( PURGE_CONFIG )); then
        say "==> Removing your agent allowlist"
        would "rm -f $CONFIG" || { rm -f "$CONFIG"; say "    removed."; }
    else
        say "==> Keeping your agent allowlist"
        say "    kept: $CONFIG"
        say "    (it is user config; --purge-config removes it)"
    fi
fi

# Only remove the directory if it is empty -- i.e. we did not keep agents.json.
if [[ -d "$SUPPORT_DIR" ]] && [[ -z "$(ls -A "$SUPPORT_DIR" 2>/dev/null)" ]]; then
    would "rmdir $SUPPORT_DIR" || rmdir "$SUPPORT_DIR"
fi

# --- Step 9: the bundles ---------------------------------------------------
remove_bundle() {
    local app="$1" id
    id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' \
          "$app/Contents/Info.plist" 2>/dev/null)" || id=""
    if [[ "$id" != "$BUNDLE_ID" ]]; then
        echo "error: refusing to delete $app" >&2
        echo "       its CFBundleIdentifier is '${id:-<unreadable>}', not $BUNDLE_ID." >&2
        return 1
    fi
    would "rm -rf $app" || { rm -rf "$app"; say "    removed: $app"; }
    return 0
}

if (( ${#candidates[@]} )); then
    say
    say "==> App bundle(s)"
    for app in "${candidates[@]}"; do
        if [[ "$app" == */.build/* ]] && (( ! INCLUDE_DEV_BUILD )); then
            say "    skipped: $app"
            say "             (a build artifact build.sh recreates; --include-dev-build removes it)"
            continue
        fi
        remove_bundle "$app" || true
    done
fi

# --- Step 11: verify independently, do not trust the steps above -----------
# Nothing was touched on a dry run, so every check below would report the
# pre-existing state as a failure -- "FAIL: SleepDisabled is 1" is true and
# completely misleading when the run was never going to change it. Bail out
# before saying it.
if (( DRY_RUN )); then
    say
    say "Dry run -- nothing was changed."
    exit 0
fi

say
say "==> Verification"
fail=0
final_state="$(read_sleep_disabled)"
case "$final_state" in
    0)       say "    ok:   SleepDisabled is 0 -- your Mac can sleep" ;;
    unknown) say "    ok:   SleepDisabled reports no value (see note above)" ;;
    *)       say "    FAIL: SleepDisabled is $final_state"; fail=1 ;;
esac

[[ -e "$RULE" ]]   && { say "    LEFT: $RULE"; fail=1; } || say "    ok:   sudoers rule gone"
[[ -e "$MARKER" ]] && { say "    LEFT: $MARKER"; fail=1; } || say "    ok:   recovery marker gone"
[[ -n "$(running_pids)" ]] && { say "    LEFT: MacAlive still running"; fail=1; } || say "    ok:   not running"
[[ -e "$CONFIG" ]] && say "    note: agents.json kept at $CONFIG"
say "    note: the login item was NOT checked -- this script has no way to."

if (( fail )); then
    say
    say "Uninstall INCOMPLETE -- see FAIL/LEFT above."
    exit 1
fi

say
say "Done. SleepDisabled is 0 and the sudoers rule is gone."
say "The login item is the one thing here that was not verified."
