#!/bin/bash
# Postfix pipe command for mapped senders: per client (config/client_senders) or
# per address (a rewrite in config/sender_routes). Called as
#
#   sender-rewrite.sh [--keep-name] <mailbox> <recipient>...
#
# with the raw message on stdin. Replaces the From header, drops Sender, and
# re-injects the message with <mailbox> as envelope sender, so the outbound mode
# sees an ordinary message from that mailbox and needs no knowledge of the mapping.
# With --keep-name the new From keeps the display name of the old one.
#
# SENDMAIL can be overridden for tests.
set -u
set -o pipefail

SENDMAIL="${SENDMAIL:-/usr/sbin/sendmail}"

keep_name=""
if [ "${1-}" = --keep-name ]; then
    keep_name=1
    shift
fi
mailbox=$1
shift

awk -v mailbox="$mailbox" -v keep_name="$keep_name" '
    # The display name of a From value, or "" if it has none that can be kept:
    # the phrase before the last "<", if no other angle bracket is in it.
    function display_name(value,    i, name) {
        i = 0
        while (match(substr(value, i + 1), /</)) i += RSTART
        if (i == 0) return ""
        name = substr(value, 1, i - 1)
        gsub(/^[ \t]+|[ \t]+$/, "", name)
        if (name ~ /[<>]/) return ""
        return name
    }
    # Called at the end of each header: writes the new From once the old one,
    # folded lines included, has been read.
    function end_header(    name) {
        if (in_from) {
            if (keep_name) name = display_name(from_value)
            print "From: " (name == "" ? mailbox : name " <" mailbox ">")
            in_from = 0
        }
    }
    in_body { print; next }
    /^\r?$/ {
        end_header()
        if (!from_done) print "From: " mailbox
        in_body = 1
        print
        next
    }
    /^[ \t]/ {                              # folded continuation of the last header
        if (in_from) { line = $0; sub(/\r$/, "", line); from_value = from_value line }
        else if (!skip) print
        next
    }
    {
        end_header()
        skip = 0
        header = tolower($0)
        if (header ~ /^from:/) {
            if (!from_done) { in_from = 1; from_value = substr($0, 6); sub(/\r$/, "", from_value) }
            from_done = 1
            skip = 1
            next
        }
        if (header ~ /^sender:/) { skip = 1; next }
        print
    }
' | "$SENDMAIL" -G -i -f "$mailbox" -- "$@"
status=$?

# Exit codes are Postfix pipe(8) sysexits. Anything else would bounce the
# message, so an unexpected failure defers it instead.
case "$status" in
    0) exit 0 ;;
    6[4-9]|7[0-8]) exit "$status" ;;
    *)
        echo "sender-rewrite: re-injection failed with status $status, deferring" >&2
        exit 75 ;;
esac
