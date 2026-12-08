#!/bin/bash
# Outbound-mode adapter: Microsoft Graph Mail.Send via the graph-send.sh
# pipe transport. Every mode adapter implements the same interface:
#
#   setup                        render config, start aux services (once, at boot)
#   token-scope                  print the OAuth scope this mode needs
#   write-token <ttl>            write this mode's token store atomically, from
#                                the token on stdin; fails if there is none
#
# GRAPH_ENDPOINT and TOKEN_FILE can be overridden, e.g. for tests.
set -eu

TOKEN_FILE="${TOKEN_FILE:-/etc/tokens/token}"

case "${1:?usage: outbound-graph.sh setup|token-scope|write-token}" in

setup)
    # GRAPH_CONCURRENCY: messages handed to Graph at once, 1 to 10 (the graph
    # transport's process limit in master.cf). Graph allows 4 concurrent requests
    # per mailbox; more and a burst from one sender gets 429 MailboxConcurrency.
    GRAPH_CONCURRENCY=${GRAPH_CONCURRENCY:-4}
    case "$GRAPH_CONCURRENCY" in
        [1-9]|10) ;;
        *)
            echo "FATAL: GRAPH_CONCURRENCY must be a number from 1 to 10, not '$GRAPH_CONCURRENCY'." >&2
            exit 1 ;;
    esac
    cat >> /etc/postfix/main.cf <<'EOF'
# OUTBOUND_MODE=graph: deliver via the Graph sendMail API (pipe transport).
# The fixed "graph" nexthop makes all recipients of a message one queue
# destination, so a message is delivered in a single pipe call / Graph request
# (multiple calls would duplicate delivery to the MIME header recipients).
default_transport = graph:graph
graph_destination_recipient_limit = 1000
EOF
    echo "graph_destination_concurrency_limit = $GRAPH_CONCURRENCY" >> /etc/postfix/main.cf

    # A half-configured or malformed setting would only show up when a message
    # fails, so stop now. The values also end up in a file graph-send.sh sources.
    for value in "${FAILURE_NOTICE_MAILBOX:-}" "${FAILURE_NOTICE_SENDER:-}"; do
        if [ -n "${FAILURE_NOTICE_MAILBOX:-}${FAILURE_NOTICE_SENDER:-}" ] \
            && ! /usr/local/bin/config-tables.sh is-mailbox "$value"; then
            echo "FATAL: set FAILURE_NOTICE_MAILBOX and FAILURE_NOTICE_SENDER together, as mailbox addresses" >&2
            exit 1
        fi
    done

    case "${FAILURE_NOTICE_ATTACH_MESSAGE:-}" in
        '') ;;
        yes)
            if [ -z "${FAILURE_NOTICE_MAILBOX:-}" ]; then
                echo "FATAL: FAILURE_NOTICE_ATTACH_MESSAGE needs FAILURE_NOTICE_MAILBOX and FAILURE_NOTICE_SENDER" >&2
                exit 1
            fi
            # A bounce normally keeps only the first 50 KB of the failed message.
            # message_size_limit is MESSAGE_SIZE_LIMIT, rendered before this runs.
            echo "bounce_size_limit = $(postconf -h message_size_limit)" >> /etc/postfix/main.cf
            ;;
        no) ;;
        *)
            echo "FATAL: FAILURE_NOTICE_ATTACH_MESSAGE must be yes or no, got '$FAILURE_NOTICE_ATTACH_MESSAGE'" >&2
            exit 1
            ;;
    esac

    # Postfix scrubs the environment of pipe(8) commands, so graph-send.sh
    # reads its settings from this file.
    mkdir -p /etc/postfix-relay
    cat > /etc/postfix-relay/graph-send.env <<EOF
GRAPH_ENDPOINT=${GRAPH_ENDPOINT:-https://graph.microsoft.com/v1.0}
TOKEN_FILE=${TOKEN_FILE}
FAILURE_NOTICE_MAILBOX=${FAILURE_NOTICE_MAILBOX:-}
FAILURE_NOTICE_SENDER=${FAILURE_NOTICE_SENDER:-}
FAILURE_NOTICE_ATTACH_MESSAGE=${FAILURE_NOTICE_ATTACH_MESSAGE:-}
EOF
    ;;

token-scope)
    echo "https://graph.microsoft.com/.default"
    ;;

write-token)
    token=$(cat)
    [ -n "$token" ] || { echo "outbound-graph: no token on stdin" >&2; exit 1; }
    umask 077
    printf '%s' "$token" > "${TOKEN_FILE}.tmp"
    # graph-send.sh runs as the pipe user "nobody" (pipe refuses postfix/root)
    chown nobody:nogroup "${TOKEN_FILE}.tmp" 2>/dev/null || true
    mv -f "${TOKEN_FILE}.tmp" "$TOKEN_FILE"
    ;;

*)
    echo "outbound-graph: unknown command '$1'" >&2
    exit 64
    ;;
esac
