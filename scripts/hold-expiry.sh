#!/bin/bash
# Keeps the hold queue (config/blocked_recipients "hold") from growing forever.
# Postfix never expires held mail by itself, so this deletes held messages older
# than HOLD_MAX_AGE, logging each one, and logs what is still held.
#
#   hold-expiry.sh max-age <value>   HOLD_MAX_AGE as seconds (0 = off), or a FATAL
#   hold-expiry.sh run               one pass: expire, then summarise
#   hold-expiry.sh loop              a pass once Postfix answers, then repeat
#
# HOLD_MAX_AGE: a number with m, h or d (10m, 12h, 14d); 0 or off disables
# expiry. Default 14d. POSTQUEUE, POSTSUPER and HOLD_EXPIRY_NOW (epoch seconds)
# can be overridden, e.g. for tests.
set -u

POSTQUEUE="${POSTQUEUE:-postqueue}"
POSTSUPER="${POSTSUPER:-postsuper}"

max_age() { # max_age <value>: seconds, 0 for off
    local value="${1:-14d}"
    case "$value" in 0|off|OFF) echo 0; return 0 ;; esac
    if [[ ! "$value" =~ ^([0-9]{1,6})([mhd])$ ]] || [ "${BASH_REMATCH[1]}" -eq 0 ]; then
        echo "FATAL: HOLD_MAX_AGE must be a number with m, h or d (like 14d), or 0 or off, not '$value'." >&2
        return 1
    fi
    case "${BASH_REMATCH[2]}" in
        m) echo $(( 10#${BASH_REMATCH[1]} * 60 )) ;;
        h) echo $(( 10#${BASH_REMATCH[1]} * 3600 )) ;;
        d) echo $(( 10#${BASH_REMATCH[1]} * 86400 )) ;;
    esac
}

human() { # human <seconds>: 15d, 3h or 12m
    if [ "$1" -ge 86400 ]; then echo "$(( $1 / 86400 ))d"
    elif [ "$1" -ge 3600 ]; then echo "$(( $1 / 3600 ))h"
    else echo "$(( $1 / 60 ))m"; fi
}

# one line per held message: "<queue-id> <arrival-epoch> <sender or -> <recipient,...>"
held() {
    "$POSTQUEUE" -j | jq -r 'select(.queue_name == "hold")
        | "\(.queue_id) \(.arrival_time) \(if .sender == "" then "-" else .sender end) \([.recipients[].address] | join(","))"'
}

run() {
    local limit now list id arrival sender rcpts age count=0 oldest=0
    limit=$(max_age "${HOLD_MAX_AGE:-}") || exit 1
    now="${HOLD_EXPIRY_NOW:-$(date +%s)}"
    list=$(held) || { echo "hold-expiry: could not read the queue" >&2; return 1; }
    local -A by_rcpt=()
    while read -r id arrival sender rcpts; do
        [ -n "$id" ] || continue
        [ "$sender" != - ] || sender=""   # a bounce has the null sender
        age=$(( now - arrival ))
        if [ "$limit" -gt 0 ] && [ "$age" -gt "$limit" ]; then
            if "$POSTSUPER" -d "$id" hold >/dev/null 2>&1; then
                echo "hold-expiry: deleted $id from=<$sender> to=<${rcpts//,/>,<}> age=$(human "$age") (HOLD_MAX_AGE=${HOLD_MAX_AGE:-14d})"
            else
                echo "hold-expiry: could not delete $id" >&2
            fi
            continue
        fi
        count=$(( count + 1 ))
        [ "$age" -le "$oldest" ] || oldest=$age
        local rcpt
        for rcpt in ${rcpts//,/ }; do by_rcpt[$rcpt]=$(( ${by_rcpt[$rcpt]:-0} + 1 )); done
    done <<< "$list"
    [ "$count" -gt 0 ] || return 0
    local summary="" key
    for key in $(printf '%s\n' "${!by_rcpt[@]}" | sort); do summary="$summary $key=${by_rcpt[$key]}"; done
    echo "hold queue: $count message(s), oldest $(human "$oldest"), by recipient:$summary"
}

loop() {
    local limit interval
    limit=$(max_age "${HOLD_MAX_AGE:-}") || exit 1
    # hourly; twice per HOLD_MAX_AGE when that is shorter, so a short test value works
    interval=3600
    if [ "$limit" -gt 0 ] && [ $(( limit / 2 )) -lt "$interval" ]; then interval=$(( limit / 2 )); fi
    [ "$interval" -ge 60 ] || interval=60
    if [ "$limit" -gt 0 ]; then
        echo "hold-expiry: held mail older than ${HOLD_MAX_AGE:-14d} is deleted, checked every $(human "$interval")"
    else
        echo "hold-expiry: off (HOLD_MAX_AGE=${HOLD_MAX_AGE}), held mail stays until someone acts"
    fi
    until "$POSTQUEUE" -j >/dev/null 2>&1; do sleep 5; done
    while true; do
        run
        sleep "$interval"
    done
}

case "${1:-}" in
    max-age) max_age "${2-}" ;;
    run) run ;;
    loop) loop ;;
    *) echo "usage: hold-expiry.sh max-age <value> | run | loop" >&2; exit 64 ;;
esac
