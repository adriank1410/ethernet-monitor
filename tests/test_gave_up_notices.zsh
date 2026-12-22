#!/usr/bin/env zsh
#
# Integration test: the "not restored — replug the adapter" banner must not
# repeat for one and the same outage. Drives run_iteration() with the real
# attempt_recovery() and notify(); only external readings and delivery are
# mocked. A user who pauses for over a minute and comes back, again and again,
# triggers a [USER WAKE] retry each time, which used to end in a new banner.
#
# Run: zsh tests/test_gave_up_notices.zsh

set -e

script_dir=${0:A:h}
repo_root=${script_dir:h}
log_file=$(mktemp -t ethmon-notices.XXXXXX)
trap 'rm -f "$log_file"' EXIT

ETHMON_NO_MAIN=1 ETHMON_LOG="$log_file" source "$repo_root/ethernet-monitor.sh"
unsetopt nounset
# The daemon runs without errexit, and notify() returns 1 for a deferred banner.
unsetopt errexit

failures=0
MOCK_TIME=1000
MOCK_HID_IDLE=1
MOCK_DISPLAY_ON=true
MOCK_CONSOLE_UID=501
MOCK_DELIVERY_WORKS=true
MOCK_IFACE="status: inactive"
MOCK_RECOVERY_WORKS=false

ifconfig()             { :; }
get_iface_status()     { print -r -- "$MOCK_IFACE"; }
get_hid_idle_seconds() { print -r -- "$MOCK_HID_IDLE"; }
get_console_uid()      { print -r -- "$MOCK_CONSOLE_UID"; }
is_display_on()        { [[ "$MOCK_DISPLAY_ON" == true ]]; }
fresh_epoch()          { print -r -- "$MOCK_TIME"; }
sleep()                { :; }
interruptible_sleep()  { :; }
rotate_log()           { :; }

# Replace only osascript's launcher, so the real _deliver_notify() decides
# whether anything is shown. Arguments: asuser <uid> osascript - <msg> <sound>.
launchctl() {
    [[ "$MOCK_DELIVERY_WORKS" == true ]] || { print "mock osascript error"; return 1; }
    _real_log_msg "[NOTIFY-DELIVERED] $5"
}

# attempt_recovery() calls ifconfig in a command substitution, where a mock could
# not change MOCK_IFACE; apply a successful reset on the log line preceding it.
functions[_real_log_msg]=$functions[log_msg]
log_msg() {
    _real_log_msg "$1"
    if [[ "$1" == "[RECOVERY]"* && "$MOCK_RECOVERY_WORKS" == true ]]; then
        MOCK_IFACE="status: active"
    fi
}

assert_count() {
    local label="$1" expected="$2" pattern="$3" actual
    actual=$(grep -cF -- "$pattern" "$log_file" || true)
    if (( actual == expected )); then
        print -- "PASS  $label"
    else
        print -- "FAIL  $label — expected $expected × '$pattern', got $actual"
        sed 's/^/  /' "$log_file"
        (( ++failures ))
    fi
}

# step <seconds> <hid idle>: advance the clock (below WAKE_THRESHOLD) and poll.
step() {
    (( MOCK_TIME += $1 ))
    MOCK_HID_IDLE=$2
    run_iteration
}

# The user is away for a while, comes back and stays; long enough for the
# USER_WAKE cooldown to pass and for both recovery attempts to fail.
away_and_back() {
    local i
    for i in {1..16}; do step 40 $(( i * 40 )); done
    for i in {1..3}; do step 40 1; done
}

# Start a scenario by unplugging the adapter, which clears its session state.
unplug_adapter() {
    MOCK_IFACE=""
    step 40 1
    : > "$log_file"
}

GAVE_UP_BANNER="[NOTIFY-DELIVERED] $MSG_GAVE_UP"

# --- 1: adapter plugged in without a cable --------------------------------
adapter_was_present=true
unplug_adapter
MOCK_IFACE="status: inactive"
for i in {1..3}; do step 40 1; done
for i in {1..5}; do away_and_back; done
assert_count "1. no cable — user returns still retry recovery" 5 "[USER WAKE]"
assert_count "1. no cable — no banner at all" 0 "[NOTIFY-DELIVERED]"

# --- 2: silent recovery of a never-active link counts as link history ------
MOCK_RECOVERY_WORKS=true
away_and_back
assert_count "2. silent retry can still restore the link" 1 "[RECOVERED]"
MOCK_RECOVERY_WORKS=false
MOCK_IFACE="status: inactive"
for i in {1..3}; do step 40 1; done
assert_count "2. later drop of that link is announced" 1 "$GAVE_UP_BANNER"

# --- 3: link drops (or cable pulled) while the user is present -------------
unplug_adapter
MOCK_IFACE="status: active"
step 40 1
MOCK_IFACE="status: inactive"
for i in {1..3}; do step 40 1; done
for i in {1..5}; do away_and_back; done
assert_count "3. user present — retries continue" 5 "[USER WAKE]"
assert_count "3. user present — exactly one banner" 1 "$GAVE_UP_BANNER"

# --- 4: link returns, then drops again → a new outage, a new banner --------
MOCK_IFACE="status: active"
step 40 1
MOCK_IFACE="status: inactive"
for i in {1..3}; do step 40 1; done
assert_count "4. new outage — announced again" 2 "$GAVE_UP_BANNER"

# --- 5: link drops while the user is away → one reminder on return ---------
unplug_adapter
MOCK_IFACE="status: active"
step 40 1
MOCK_IFACE="status: inactive"
for i in {1..3}; do step 40 $(( 300 + i * 40 )); done
assert_count "5. user away — first banner" 1 "$GAVE_UP_BANNER"
for i in {1..5}; do away_and_back; done
assert_count "5. user away — one more after the return, then silence" 2 "$GAVE_UP_BANNER"

# --- 6: banner deferred by a dark display counts once it is delivered ------
unplug_adapter
MOCK_IFACE="status: active"
step 40 1
MOCK_IFACE="status: inactive"
recovery_failures=1
link_was_active=false
last_recovery_at=0
# Display goes dark during the last attempt: on for the recovery gate, off for notify.
display_checks=$(mktemp -t ethmon-display.XXXXXX)
is_display_on() { print x >> "$display_checks"; (( $(wc -l < "$display_checks") == 1 )); }
step 40 1
rm -f "$display_checks"
is_display_on() { [[ "$MOCK_DISPLAY_ON" == true ]]; }
assert_count "6. dark display — banner held back" 0 "$GAVE_UP_BANNER"
step 40 1
assert_count "6. display on — deferred banner delivered" 1 "$GAVE_UP_BANNER"
for i in {1..3}; do away_and_back; done
assert_count "6. deferred banner is not repeated" 1 "$GAVE_UP_BANNER"

# --- 7: link drops at the login window → banner waits for the login --------
unplug_adapter
MOCK_IFACE="status: active"
step 40 1
MOCK_CONSOLE_UID=0
MOCK_IFACE="status: inactive"
for i in {1..3}; do step 40 1; done
assert_count "7. login window — nothing shown" 0 "$GAVE_UP_BANNER"
MOCK_CONSOLE_UID=501
step 40 1
assert_count "7. after login — banner delivered" 1 "$GAVE_UP_BANNER"
for i in {1..3}; do away_and_back; done
assert_count "7. after login — not repeated" 1 "$GAVE_UP_BANNER"

# --- 8: link recovers before anybody logs in → no outdated banner ----------
unplug_adapter
MOCK_IFACE="status: active"
step 40 1
MOCK_CONSOLE_UID=""
MOCK_IFACE="status: inactive"
for i in {1..3}; do step 40 1; done
MOCK_IFACE="status: active"
step 40 1
MOCK_CONSOLE_UID=501
for i in {1..2}; do step 40 1; done
assert_count "8. recovered before login — no banner" 0 "$GAVE_UP_BANNER"

# --- 9: macOS rejects the banner → not counted, shown on the next return ---
unplug_adapter
MOCK_IFACE="status: active"
step 40 1
MOCK_DELIVERY_WORKS=false
MOCK_IFACE="status: inactive"
for i in {1..3}; do step 40 1; done
MOCK_DELIVERY_WORKS=true
for i in {1..3}; do away_and_back; done
assert_count "9. failed delivery — shown once on the next return" 1 "$GAVE_UP_BANNER"

# --- 10: daemon starts with adapter but no cable, cable plugged in later ---
unplug_adapter
first_link_up=true
MOCK_IFACE="status: inactive"
for i in {1..3}; do step 40 1; done
MOCK_IFACE="status: active"
step 40 1
assert_count "10. cable plugged in after daemon start — announced" 1 "[NOTIFY-DELIVERED] $MSG_CONNECTED"

# --- 11: link comes up right after daemon start → stays silent -------------
unplug_adapter
first_link_up=true
MOCK_IFACE="status: active"
step 40 1
assert_count "11. ordinary boot — silent" 0 "[NOTIFY-DELIVERED]"

if (( failures > 0 )); then
    print -- "$failures test(s) FAILED"
    exit 1
fi
print -- "All gave-up notice tests PASSED"
