#!/bin/bash
# The one reader of the config files: every line of config/ goes through
# read_entries here and comes out as a Postfix table, SASL account or setting.
# Any bad entry is a FATAL and a non-zero exit. Run the two steps in this order:
#
#   access <config-dir>          allowed_senders, client_accounts and
#                                blocked_recipients into their tables,
#                                trusted_networks checked. Prints the
#                                value for mynetworks; logs go to stderr.
#   sender-policy <config-dir>   sender_routes and client_senders into their
#                                tables, the routes file for graph-send.sh and
#                                the sender policy. Changes main.cf, so run it
#                                once that is rendered. Needs POSTFIX_HOSTNAME,
#                                as does access.
#   is-mailbox <value>           exit 0 if the value is a mailbox address
set -eu

fatal() { echo "FATAL: $1" >&2; exit 1; }

# read_entries <file>: fills ENTRIES with the lines that hold something, without
# their line endings. A missing file has no entries. Comments are whole lines
# only: an inline '#' means something different in each file, and in a password
# it is a '#'. A byte order mark, as Windows editors write them, is dropped. Runs in
# the calling shell, so that a FATAL can stop it.
read_entries() {
    local line first=yes
    ENTRIES=()
    [ -f "$1" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        [ -z "$first" ] || line=${line#$'\xef\xbb\xbf'}
        first=""
        while [[ "$line" == *$'\r' ]]; do line=${line%$'\r'}; done
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] || ENTRIES+=("$line")
    done < "$1"
}

is_mailbox() { [[ "$1" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+$ ]]; }
looks_like_ip() { [[ "$1" =~ ^[0-9]+(\.[0-9]+){3}(/[0-9]+)?$ || "$1" == *:* ]]; }

# message_size [<value>]: MESSAGE_SIZE_LIMIT as bytes. The value is bytes, or a
# number with K or M (1024-based); empty means the default, 50M. It must lie
# between 1M (a bare "30" is a typo for 30M, not 30 bytes) and 150M, Exchange
# Online's largest message.
message_size() {
    local value="${1:-50M}" number bytes
    [[ "$value" =~ ^([0-9]{1,12})([KkMm]?)$ ]] \
        || fatal "MESSAGE_SIZE_LIMIT must be bytes, or a number with K or M like 30M, not '$value'."
    number=$((10#${BASH_REMATCH[1]}))
    case "${BASH_REMATCH[2]}" in
        K|k) bytes=$((number * 1024)) ;;
        M|m) bytes=$((number * 1048576)) ;;
        *) bytes=$number ;;
    esac
    [ "$bytes" -ge 1048576 ] && [ "$bytes" -le 157286400 ] \
        || fatal "MESSAGE_SIZE_LIMIT '$value' is $bytes bytes, outside 1M to 150M."
    echo "$bytes"
}

# cidr_errors <table>: Postfix only warns about a bad cidr line and then ignores
# it, so this prints those warnings, and succeeds if there are any.
cidr_errors() { postmap -q 0.0.0.0 "cidr:$1" 2>&1 | grep -E 'warning|fatal'; }

# One address per line, first field, lowercased. Anything not on the list is
# rejected at MAIL FROM time.
load_allowed_senders() { # load_allowed_senders <config-dir>
    local file=$1/allowed_senders entry address
    [ -s "$file" ] || fatal "$file is missing or empty - no sender would be allowed."
    read_entries "$file"
    [ "${#ENTRIES[@]}" -gt 0 ] || fatal "$file holds only comments or blank lines - no sender would be allowed."
    for entry in "${ENTRIES[@]}"; do
        read -r address _ <<< "$entry"
        printf '%s OK\n' "${address,,}"
    done > /etc/postfix/allowed_senders
    postmap hash:/etc/postfix/allowed_senders
}

# Lines of "username password" become SASL logins. Passwords may hold '#', and
# anything after the password is ignored.
load_client_accounts() { # load_client_accounts <config-dir>
    local entry user pass
    rm -f /etc/sasldb2
    read_entries "$1/client_accounts"
    [ "${#ENTRIES[@]}" -gt 0 ] || return 0
    for entry in "${ENTRIES[@]}"; do
        read -r user pass _ <<< "$entry"
        printf '%s' "$pass" | saslpasswd2 -p -c -u "$POSTFIX_HOSTNAME" "$user"
    done
    chown postfix:sasl /etc/sasldb2 2>/dev/null || chown postfix /etc/sasldb2
    chmod 640 /etc/sasldb2
    echo "Loaded $(sasldblistusers2 | wc -l) SASL client account(s)." >&2
}

# One IP or CIDR per line, with inline comments. These clients may relay without
# authentication. Postfix accepts a bad entry at boot without complaint, so each
# one is checked here. Prints the value for mynetworks.
trusted_networks() { # trusted_networks <config-dir>
    local file=$1/trusted_networks networks="" line entry extra check_table table_errors
    read_entries "$file"
    check_table=$(mktemp)
    for line in "${ENTRIES[@]}"; do
        line=${line%%#*}
        read -r entry extra <<< "${line//$'\r'/}"
        [ -z "$extra" ] || fatal "$file: expected one IP or CIDR per line, got '$entry $extra'"
        looks_like_ip "$entry" || fatal "$file: '$entry' is not an IP or CIDR"
        # Postfix reads /00 as /0 too
        [[ ! "$entry" =~ /0+$ ]] || fatal "$file: '$entry' would trust every address (open relay)"
        printf '%s OK\n' "$entry" > "$check_table"
        if table_errors=$(cidr_errors "$check_table"); then
            fatal "$file: invalid entry '$entry': $table_errors"
        fi
        # mynetworks writes IPv6 addresses in brackets
        case "$entry" in
            *:*/*) entry="[${entry%/*}]/${entry##*/}" ;;
            *:*) entry="[$entry]" ;;
        esac
        networks="$networks $entry"
    done
    rm -f "$check_table"
    echo "Loaded $(printf '%s' "$networks" | wc -w) trusted network(s)." >&2
    printf '%s\n' "$networks"
}

# Lines of "<address-or-domain> [reject|hold|discard]", with inline comments.
# Mail to such a recipient is refused with 550 (reject, the default), parked in
# the hold queue (hold) or accepted and dropped (discard). Checked at RCPT TO for
# every client. hold and discard act on the whole message, as Postfix does. A
# domain also covers its subdomains. Always writes the table, empty without file.
load_blocked_recipients() { # load_blocked_recipients <config-dir>
    local file=$1/blocked_recipients table=/etc/postfix/blocked_recipients line key action extra
    local -A seen=()
    local -i rejects=0 holds=0 discards=0
    read_entries "$file"
    : > "$table"
    for line in "${ENTRIES[@]}"; do
        line=${line%%#*}
        read -r key action extra <<< "${line//$'\r'/}"
        [ -z "$extra" ] || fatal "$file: expected '<address-or-domain> [reject|hold|discard]', got '$key $action $extra'"
        is_mailbox "$key" || [[ "$key" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]] \
            || fatal "$file: '$key' is neither an address nor a domain"
        key=${key,,}
        [ -z "${seen[$key]:-}" ] || fatal "$file: '$key' is listed twice"
        seen[$key]=1
        case "${action,,}" in
            ''|reject) printf '%s 550 5.7.1 blocked by the relay (config/blocked_recipients)\n' "$key"; rejects+=1 ;;
            hold) printf '%s HOLD blocked by the relay (config/blocked_recipients)\n' "$key"; holds+=1 ;;
            discard) printf '%s DISCARD blocked by the relay (config/blocked_recipients)\n' "$key"; discards+=1 ;;
            *) fatal "$file: unknown action '$action' for '$key', expected reject, hold or discard" ;;
        esac >> "$table"
        # a typo here silently swallows a whole domain's mail
        if [[ "$key" != *@* && "${action,,}" =~ ^(hold|discard)$ ]]; then
            echo "WARNING: $file: '$key ${action,,}' applies to every address at $key and its subdomains, without an error to the sender." >&2
        fi
    done
    postmap "hash:$table"
    [ "${#seen[@]}" -eq 0 ] \
        || echo "Loaded ${#seen[@]} blocked recipient(s): $rejects reject, $holds hold, $discards discard." >&2
}

is_account() { # is_account <config-dir> <name>
    local entry user
    read_entries "$1/client_accounts"
    for entry in "${ENTRIES[@]}"; do
        read -r user _ <<< "$entry"
        [ "$user" != "$2" ] || return 0
    done
    return 1
}

# Lines of "<ip-or-cidr|account> <mailbox>". A mapped client always sends as its
# mailbox, whatever it puts in MAIL FROM or From. A bad entry is fatal: skipping
# it would silently let that client pick its own sender.
load_client_senders() { # load_client_senders <config-dir>
    local file=$1/client_senders line client mailbox extra cidr_problem
    read_entries "$file"
    [ "${#ENTRIES[@]}" -gt 0 ] || return 0
    local -a mappings=("${ENTRIES[@]}")
    : > /etc/postfix/client_sender_filter.cidr
    : > /etc/postfix/client_sender_accept.cidr
    : > /etc/postfix/client_sender_filter_accounts
    : > /etc/postfix/client_sender_accept_accounts
    for line in "${mappings[@]}"; do
        read -r client mailbox extra <<< "${line//$'\r'/}"
        [ -n "$mailbox" ] && [ -z "$extra" ] \
            || fatal "$file: expected '<ip-or-cidr|account> <mailbox>' for '$client'"
        is_mailbox "$mailbox" || fatal "$file: '$mailbox' is not a mailbox address"
        mailbox=${mailbox,,}
        is_sendable "$mailbox" \
            || fatal "$file: '$mailbox' (for '$client') is neither in allowed_senders nor routed"

        if looks_like_ip "$client"; then
            printf '%s FILTER sender-rewrite:%s\n' "$client" "$mailbox" >> /etc/postfix/client_sender_filter.cidr
            printf '%s OK\n' "$client" >> /etc/postfix/client_sender_accept.cidr
        else
            is_account "$1" "$client" || fatal "$file: account '$client' is not in client_accounts"
            # smtpd_sasl_local_domain makes Postfix see the login as user@hostname
            printf '%s@%s FILTER sender-rewrite:%s\n' "$client" "$POSTFIX_HOSTNAME" "$mailbox" >> /etc/postfix/client_sender_filter_accounts
            printf '%s@%s OK\n' "$client" "$POSTFIX_HOSTNAME" >> /etc/postfix/client_sender_accept_accounts
        fi
    done

    if cidr_problem=$(cidr_errors /etc/postfix/client_sender_filter.cidr); then
        fatal "$file: invalid IP entry: $cidr_problem"
    fi
    postmap hash:/etc/postfix/client_sender_filter_accounts
    postmap hash:/etc/postfix/client_sender_accept_accounts

    CLIENT_FILTERS="check_client_access cidr:/etc/postfix/client_sender_filter.cidr, \
check_sasl_access hash:/etc/postfix/client_sender_filter_accounts, "
    CLIENT_ACCEPTS="check_client_access cidr:/etc/postfix/client_sender_accept.cidr, \
check_sasl_access hash:/etc/postfix/client_sender_accept_accounts, "
    TRANSPORTS+=(sender-rewrite)
    echo "Loaded ${#mappings[@]} client sender mapping(s)." >&2
}

# Lines of "<address> via <mailbox>", "<address> connector",
# "<address> rewrite <new-address>" or "<address> rewrite <new-address> via
# <mailbox>". Each address is accepted at MAIL FROM, from any client, without a
# line in allowed_senders.
#   via        graph mode posts the message to <mailbox>/sendMail (sender routes
#              file for graph-send.sh); envelope and headers stay as they are
#   connector  sent by SMTP to CONNECTOR_HOST, an Exchange inbound connector,
#              envelope and headers as they are, in either outbound mode
#   rewrite    envelope sender and From become <new-address>, the display name
#              kept; with via, <new-address> is then posted via <mailbox>
# A bad entry is fatal, as in client_senders. Runs before load_client_senders,
# whose mailboxes may be routed addresses.
load_sender_routes() { # load_sender_routes <config-dir>
    local file=$1/sender_routes line address w1 v1 w2 v2 extra mailbox
    local -A rewrite=() via=() route=() connector=()
    local -a order=()
    rm -f "$ROUTES_FILE" "$CONNECTOR_TABLE" "$CONNECTOR_TABLE.db"
    read_entries "$file"
    [ "${#ENTRIES[@]}" -gt 0 ] || return 0
    local -a lines=("${ENTRIES[@]}")
    for line in "${lines[@]}"; do
        read -r address w1 v1 w2 v2 extra <<< "${line//$'\r'/}"
        if [ "$w1" = via ] && [ -n "$v1" ] && [ -z "$w2" ]; then
            via[${address,,}]=${v1,,}
        elif [ "$w1" = connector ] && [ -z "$v1" ]; then
            connector[${address,,}]=1
        elif [ "$w1" = rewrite ] && [ -n "$v1" ] && [ -z "$w2" ]; then
            rewrite[${address,,}]=${v1,,}
        elif [ "$w1" = rewrite ] && [ -n "$v1" ] && [ "$w2" = via ] && [ -n "$v2" ] && [ -z "$extra" ]; then
            rewrite[${address,,}]=${v1,,}
            via[${address,,}]=${v2,,}
        else
            fatal "$file: expected '<address> via <mailbox>', '<address> connector', '<address> rewrite <new-address>' or '<address> rewrite <new-address> via <mailbox>' for '$address'"
        fi
        for mailbox in "$address" ${v1:+"$v1"} ${v2:+"$v2"}; do
            is_mailbox "$mailbox" || fatal "$file: '$mailbox' is not a mail address"
        done
        address=${address,,}
        for mailbox in "${order[@]}"; do
            [ "$mailbox" != "$address" ] || fatal "$file: '$address' is listed twice"
        done
        order+=("$address")
    done

    # graph-send.sh looks up the final envelope sender: the address itself, or
    # what it is rewritten to
    for address in "${order[@]}"; do
        [ -n "${via[$address]+x}" ] || continue
        mailbox=${rewrite[$address]-$address}
        [ "${route[$mailbox]-${via[$address]}}" = "${via[$address]}" ] \
            || fatal "$file: '$mailbox' is routed via both '${route[$mailbox]}' and '${via[$address]}'"
        route[$mailbox]=${via[$address]}
        [ -z "${connector[$mailbox]+x}" ] \
            || fatal "$file: '$mailbox' is sent both by the connector and via '${via[$address]}'"
    done
    for address in "${order[@]}"; do
        [ -n "${rewrite[$address]+x}" ] || continue
        mailbox=${rewrite[$address]}
        [ "$mailbox" != "$address" ] || fatal "$file: '$address' is rewritten to itself"
        [ -z "${rewrite[$mailbox]+x}" ] \
            || fatal "$file: '$address' is rewritten to '$mailbox', which is rewritten itself"
        [ -n "${route[$mailbox]+x}" ] || [ -n "${connector[$mailbox]+x}" ] \
            || grep -qxF -- "$mailbox OK" /etc/postfix/allowed_senders \
            || fatal "$file: '$mailbox' (for '$address') is neither in allowed_senders nor routed"
    done
    [ "${#connector[@]}" -eq 0 ] || load_connector "$file" "${!connector[@]}"

    : > /etc/postfix/sender_route_filter
    : > /etc/postfix/sender_route_accept
    for address in "${order[@]}"; do
        [ -z "${rewrite[$address]+x}" ] \
            || printf '%s FILTER address-rewrite:%s\n' "$address" "${rewrite[$address]}" >> /etc/postfix/sender_route_filter
        printf '%s OK\n' "$address" >> /etc/postfix/sender_route_accept
    done
    postmap hash:/etc/postfix/sender_route_filter
    postmap hash:/etc/postfix/sender_route_accept
    mkdir -p "${ROUTES_FILE%/*}"
    for address in "${order[@]}"; do
        mailbox=${rewrite[$address]-$address}
        [ -z "${route[$mailbox]+x}" ] || printf '%s %s\n' "$mailbox" "${route[$mailbox]}"
    done | sort -u > "$ROUTES_FILE"
    chmod 644 "$ROUTES_FILE"

    ROUTE_FILTER="check_sender_access hash:/etc/postfix/sender_route_filter, "
    ROUTE_ACCEPT="check_sender_access hash:/etc/postfix/sender_route_accept, "
    [ "${#rewrite[@]}" -eq 0 ] || TRANSPORTS+=(address-rewrite)
    echo "Loaded ${#lines[@]} sender route(s)." >&2
}

# load_connector <file> <address>...: these senders' mail goes by SMTP to the
# Exchange inbound connector at CONNECTOR_HOST, which must take TLS and show a
# certificate for its name. CONNECTOR_CLIENT_CERT=yes presents the relay's own
# certificate, for a connector that identifies the relay by it.
# CONNECTOR_CA_FILE replaces the CA bundle, for tests.
load_connector() {
    local file=$1 host=${CONNECTOR_HOST:-} port=${CONNECTOR_PORT:-25} address
    shift
    [ -n "$host" ] || fatal "$file: connector routes need CONNECTOR_HOST, the tenant's MX host"
    [[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] \
        || fatal "CONNECTOR_HOST must be a host name, not '$host'"
    [[ "$port" =~ ^[0-9]{1,5}$ ]] && [ "$port" -ge 1 ] && [ "$port" -le 65535 ] \
        || fatal "CONNECTOR_PORT must be a port number, not '$port'"
    case "${CONNECTOR_CLIENT_CERT:-no}" in
        yes)
            postconf -P "connector/unix/smtp_tls_cert_file=/etc/postfix/cert.pem" \
                "connector/unix/smtp_tls_key_file=/etc/postfix/key.pem" ;;
        no) ;;
        *) fatal "CONNECTOR_CLIENT_CERT must be yes or no, not '$CONNECTOR_CLIENT_CERT'" ;;
    esac
    if [ -n "${CONNECTOR_CA_FILE:-}" ]; then
        [ -f "$CONNECTOR_CA_FILE" ] || fatal "CONNECTOR_CA_FILE '$CONNECTOR_CA_FILE' does not exist"
        postconf -P "connector/unix/smtp_tls_CAfile=$CONNECTOR_CA_FILE"
    fi
    for address; do
        printf '%s connector:[%s]:%s\n' "$address" "${host,,}" "$port"
    done | sort > "$CONNECTOR_TABLE"
    postmap "hash:$CONNECTOR_TABLE"
    # a null sender (a bounce) is no key here, so bounces keep the default transport
    postconf -e "sender_dependent_default_transport_maps = hash:$CONNECTOR_TABLE"
    echo "Connector: $# sender(s) go by SMTP to [${host,,}]:$port." >&2
}

# is_sendable <address>: in allowed_senders, or routed via a mailbox or the connector
is_sendable() {
    local table
    grep -qxF -- "$1 OK" /etc/postfix/allowed_senders && return 0
    for table in "$ROUTES_FILE" "$CONNECTOR_TABLE"; do
        [ -f "$table" ] && awk -v a="$1" '$1 == a { found = 1 } END { exit !found }' "$table" && return 0
    done
    return 1
}

# The sender policy for both mapping files. Without entries in either, the
# policy in main.cf stays untouched. FILTER does not end the restriction list,
# so a second pass accepts the mapped message. On a double match the last
# FILTER wins, so the order is the precedence: account over IP over address.
write_sender_policy() {
    local transport
    [ -n "$CLIENT_ACCEPTS$ROUTE_ACCEPT" ] || return 0
    postconf -e "smtpd_sender_restrictions = \
${ROUTE_FILTER}${CLIENT_FILTERS}${CLIENT_ACCEPTS}${ROUTE_ACCEPT}\
check_sender_access hash:/etc/postfix/allowed_senders, reject"
    # one pipe call per message, or Graph would deliver to the header recipients twice
    for transport in "${TRANSPORTS[@]}"; do
        postconf -e "${transport}_destination_recipient_limit = 1000"
    done
}

# where graph-send.sh finds the routes: "<envelope-sender> <mailbox>" per line
ROUTES_FILE=/etc/postfix-relay/sender_routes
# sender -> connector transport, for sender_dependent_default_transport_maps
CONNECTOR_TABLE=/etc/postfix/sender_transport
CLIENT_FILTERS="" CLIENT_ACCEPTS="" ROUTE_FILTER="" ROUTE_ACCEPT=""
TRANSPORTS=()

case "${1:?usage: config-tables.sh access|sender-policy <config-dir>, is-mailbox <value> or message-size [<value>]}" in

access)
    load_allowed_senders "${2:?config directory}"
    load_client_accounts "$2"
    load_blocked_recipients "$2"
    trusted_networks "$2"
    ;;

sender-policy)
    load_sender_routes "${2:?config directory}"
    load_client_senders "$2"
    write_sender_policy
    ;;

is-mailbox)
    is_mailbox "${2-}"
    ;;

message-size)
    message_size "${2-}"
    ;;

*)
    echo "config-tables: unknown command '$1'" >&2
    exit 64
    ;;
esac
