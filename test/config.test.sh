#!/usr/bin/env bash
# Tests for scripts/config-tables.sh, the one reader of the config files. Each
# case writes its config inline, runs the module and checks the tables and
# FATALs. postmap, saslpasswd2 and Debian's mawk exist only in the image, so
# this file copies itself into a throwaway relay container and runs there. No
# stack, no network, nothing mounted.
#
#   ./test/config.test.sh
set -u

if [ "${1:-}" != --in-image ]; then
    cd "$(dirname "$0")/.." || exit 1
    docker compose -p postfix-oauth-test-graph -f test/compose.graph.test.yml build --quiet relay || exit 1
    MSYS_NO_PATHCONV=1 docker run --rm -i --entrypoint bash postfix-oauth-test-graph-relay \
        -c 'cat > /tmp/config.test.sh && exec bash /tmp/config.test.sh --in-image' < test/config.test.sh
    exit $?
fi

export POSTFIX_HOSTNAME=mailrelay.test
MODULE=/usr/local/bin/config-tables.sh
POSTFIX=/etc/postfix
CR=$'\r'
cp "$POSTFIX/main.cf" /tmp/main.cf.orig
cp "$POSTFIX/master.cf" /tmp/master.cf.orig
DEFAULT_RESTRICTIONS=$(postconf -h smtpd_sender_restrictions)

pass=0; fail=0
check() { # check <name> <expected> <actual>
    if [ "$3" = "$2" ]; then
        echo "PASS: $1"; pass=$((pass+1))
    else
        echo "FAIL: $1"; echo "  expected: $(printf '%q' "$2")"; echo "  actual:   $(printf '%q' "$3")"; fail=$((fail+1))
    fi
}

# A new, valid minimum: one allowed sender and nothing else, as on a fresh container.
fresh() {
    rm -rf /config /etc/sasldb2 "$POSTFIX"/allowed_senders* "$POSTFIX"/client_sender_* "$POSTFIX"/sender_route_* /etc/postfix-relay/sender_routes "$POSTFIX"/sender_transport* "$POSTFIX"/blocked_recipients*
    cp /tmp/main.cf.orig "$POSTFIX/main.cf"
    cp /tmp/master.cf.orig "$POSTFIX/master.cf"
    unset CONNECTOR_HOST CONNECTOR_PORT CONNECTOR_CLIENT_CERT CONNECTOR_CA_FILE
    mkdir /config
    printf 'printers@example.com\n' > /config/allowed_senders
}
config() { printf '%s' "$2" > "/config/$1"; } # config <file> <exact content>

# load: both steps, as the entrypoint runs them. Leaves MYNETWORKS, ERR and RC.
load() {
    RC=0
    MYNETWORKS=$("$MODULE" access "${1:-/config}" 2>/tmp/err) || RC=$?
    ERR=$(cat /tmp/err)
    if [ "$RC" -eq 0 ]; then
        "$MODULE" sender-policy "${1:-/config}" >/tmp/out 2>/tmp/err || RC=$?
        ERR="$ERR"$'\n'"$(cat /tmp/out /tmp/err)"
    fi
}
refused() { # refused <name> <the exact FATAL line>
    if [ "$RC" -eq 1 ] && printf '%s\n' "$ERR" | grep -qxF -- "$2"; then
        check "$1" ok ok
    else
        check "$1" "exit 1, $2" "exit $RC, $ERR"
    fi
}
refused_like() { # refused_like <name> <regex for the whole FATAL line>
    if [ "$RC" -eq 1 ] && printf '%s\n' "$ERR" | grep -qxE -- "$2"; then
        check "$1" ok ok
    else
        check "$1" "exit 1, /$2/" "exit $RC, $ERR"
    fi
}
accepted() { check "$1: boots" "0" "$RC"; } # accepted <name>
logged() { # logged <name> <the exact line>
    if printf '%s\n' "$ERR" | grep -qxF -- "$2"; then check "$1" ok ok; else check "$1" "$2" "$ERR"; fi
}
not_logged() { # not_logged <name> <regex>
    if printf '%s\n' "$ERR" | grep -qE -- "$2"; then check "$1" "absent" "$ERR"; else check "$1" absent absent; fi
}
table() { cat "$POSTFIX/$1"; }
accounts() { sasldblistusers2 | sort; }
sasldb_exists() { if [ -e /etc/sasldb2 ]; then echo yes; else echo no; fi; }
in_sasldb() { if grep -qaF -- "$1" /etc/sasldb2; then echo yes; else echo no; fi; }
tables_absent() { # tables_absent <name>
    local found
    found=$(ls "$POSTFIX"/client_sender_* 2>/dev/null)
    check "$1" "" "$found"
}

# ------------------------------------------------------------ allowed_senders
fresh; rm /config/allowed_senders; load
refused "allowed_senders missing" "FATAL: /config/allowed_senders is missing or empty - no sender would be allowed."

fresh; config allowed_senders ''; load
refused "allowed_senders empty" "FATAL: /config/allowed_senders is missing or empty - no sender would be allowed."

COMMENT_ONLY="FATAL: /config/allowed_senders holds only comments or blank lines - no sender would be allowed."
fresh; config allowed_senders $'# only a comment\n'; load
refused "allowed_senders comment-only" "$COMMENT_ONLY"
fresh; config allowed_senders $'\n   \n\t\n'; load
refused "allowed_senders blank lines only" "$COMMENT_ONLY"
fresh; config allowed_senders $'  # indented\r\n\r\n'; load
refused "allowed_senders comment-only, CRLF" "$COMMENT_ONLY"
fresh; config allowed_senders '# no final newline'; load
refused "allowed_senders comment-only, no final newline" "$COMMENT_ONLY"

fresh
config allowed_senders $'# comment\n\nPrinters@Example.COM\n  indented@example.com\n\ttabbed@example.com\n  # indented comment\nnoted@example.com # a note\ntwo@example.com three@example.com\n'
load
accepted "allowed_senders"
check "allowed_senders: first field, lowercased, without comments" \
    $'printers@example.com OK\nindented@example.com OK\ntabbed@example.com OK\nnoted@example.com OK\ntwo@example.com OK' \
    "$(table allowed_senders)"
check "allowed_senders: postmap finds a lowercased address" "OK" "$(postmap -q printers@example.com hash:$POSTFIX/allowed_senders)"
check "allowed_senders: postmap finds an address with a note" "OK" "$(postmap -q noted@example.com hash:$POSTFIX/allowed_senders)"
check "allowed_senders: a second field is no address" "" "$(postmap -q three@example.com hash:$POSTFIX/allowed_senders)"

fresh; config allowed_senders $'# comment\r\nOne@example.com\r\n\r\nnoted@example.com # note\r\n'; load
accepted "allowed_senders CRLF"
check "allowed_senders CRLF: no CR in the table" $'one@example.com OK\nnoted@example.com OK' "$(table allowed_senders)"
check "allowed_senders CRLF: postmap finds the address" "OK" "$(postmap -q one@example.com hash:$POSTFIX/allowed_senders)"

fresh; config allowed_senders $'one@example.com\ntwo@example.com'; load
accepted "allowed_senders without final newline"
check "allowed_senders without final newline: last address kept" $'one@example.com OK\ntwo@example.com OK' "$(table allowed_senders)"

fresh; config allowed_senders $'\xc3\x84@EXAMPLE.com\n'; load
check "allowed_senders: lowercases ASCII only, other bytes stay" $'\xc3\x84@example.com OK' "$(table allowed_senders)"

# A byte order mark, as Windows editors write them, is not part of the first line
BOM=$'\xef\xbb\xbf'
fresh; config allowed_senders "${BOM}One@example.com"$'\ntwo@example.com\n'; load
accepted "allowed_senders with a BOM"
check "allowed_senders with a BOM: first address intact" $'one@example.com OK\ntwo@example.com OK' "$(table allowed_senders)"
fresh; config allowed_senders "${BOM}# comment"$'\none@example.com\n'; load
check "allowed_senders with a BOM before a comment" 'one@example.com OK' "$(table allowed_senders)"
fresh; config allowed_senders "$BOM"; load
refused "allowed_senders with only a BOM" "$COMMENT_ONLY"
fresh; config allowed_senders $'one@example.com\n'"${BOM}two@example.com"$'\n'; load
check "allowed_senders: only the first line can have a BOM" $'one@example.com OK\n'"${BOM}two@example.com OK" "$(table allowed_senders)"

# ------------------------------------------------------------ client_accounts
fresh; load
accepted "client_accounts missing"
check "client_accounts missing: no sasldb" no "$(sasldb_exists)"
not_logged "client_accounts missing: no count logged" 'SASL client account'

fresh; config client_accounts ''; load
accepted "client_accounts empty"
check "client_accounts empty: no sasldb" no "$(sasldb_exists)"
not_logged "client_accounts empty: no count logged" 'SASL client account'

fresh; config client_accounts $'# no accounts yet\n\n  # really none\n'; load
accepted "client_accounts comment-only"
check "client_accounts comment-only: no sasldb" no "$(sasldb_exists)"
not_logged "client_accounts comment-only: no count logged" 'SASL client account'

fresh; config client_accounts $'# no accounts yet\r\n\r\n'; load
accepted "client_accounts comment-only, CRLF"
check "client_accounts comment-only, CRLF: no sasldb" no "$(sasldb_exists)"

fresh; config client_accounts $'lobby pw-lobby\nhr pw-hr\n'; load
accepted "client_accounts"
check "client_accounts: accounts in the hostname's realm" \
    $'hr@mailrelay.test: userPassword\nlobby@mailrelay.test: userPassword' "$(accounts)"
logged "client_accounts: count logged" "Loaded 2 SASL client account(s)."
check "client_accounts: sasldb owner and mode" "postfix:sasl 640" "$(stat -c '%U:%G %a' /etc/sasldb2)"
check "client_accounts: password stored" yes "$(in_sasldb pw-lobby)"

fresh; config client_accounts "${BOM}lobby pw-lobby"$'\n'; load
check "client_accounts with a BOM: the name is intact" 'lobby@mailrelay.test: userPassword' "$(accounts)"

fresh; config client_accounts $'lobby pw-lobby\nhr pw-last'; load
accepted "client_accounts without final newline"
check "client_accounts without final newline: last account kept" \
    $'hr@mailrelay.test: userPassword\nlobby@mailrelay.test: userPassword' "$(accounts)"
logged "client_accounts without final newline: count" "Loaded 2 SASL client account(s)."
check "client_accounts without final newline: last password stored" yes "$(in_sasldb pw-last)"

fresh; config client_accounts $'# comment\r\nlobby pw-lobby\r\n\r\nhr pw-hr\r\n'; load
accepted "client_accounts CRLF"
check "client_accounts CRLF: both accounts" \
    $'hr@mailrelay.test: userPassword\nlobby@mailrelay.test: userPassword' "$(accounts)"
check "client_accounts CRLF: the password is stored" yes "$(in_sasldb pw-lobby)"
check "client_accounts CRLF: the CR is not part of the password" no "$(in_sasldb "pw-lobby$CR")"
check "client_accounts CRLF: not in the last one either" no "$(in_sasldb "pw-hr$CR")"

fresh; config client_accounts $'lobby pw-lobby\r\nhr pw-hr'; load
check "client_accounts mixed endings: CR removed" no "$(in_sasldb "pw-lobby$CR")"
check "client_accounts mixed endings: last account kept" yes "$(in_sasldb pw-hr)"

fresh; config client_accounts $'lobby Pw#with#hash\nhr #starts-with-hash\nhome ends-with-hash#\r\n'; load
accepted "client_accounts passwords with #"
check "client_accounts: # inside a password is kept" yes "$(in_sasldb 'Pw#with#hash')"
check "client_accounts: # opening a password is kept" yes "$(in_sasldb '#starts-with-hash')"
check "client_accounts: # closing a password is kept" yes "$(in_sasldb 'ends-with-hash#')"
check "client_accounts: and its CR is gone" no "$(in_sasldb "ends-with-hash#$CR")"
logged "client_accounts passwords with #: count" "Loaded 3 SASL client account(s)."

fresh; config client_accounts $'#off pw-off\n   # off-too pw-off-too\n  on pw-on\n'; load
check "client_accounts: comment lines make no account, indented ones work" "on@mailrelay.test: userPassword" "$(accounts)"

fresh; config client_accounts $'lobby pw-lobby third-field # and more\nhr\tpw-hr\tthird-too\r\n'; load
accepted "client_accounts third field"
check "client_accounts: third field is ignored" no "$(in_sasldb third-field)"
check "client_accounts: password before a third field is stored" yes "$(in_sasldb pw-lobby)"
check "client_accounts: third field with CRLF is ignored" no "$(in_sasldb third-too)"

fresh; config client_accounts $'lobby pa\rss\n'; load
check "client_accounts: a CR inside a password stays" yes "$(in_sasldb $'pa\rss')"

fresh; config client_accounts $'lobby back\\slash\n'; load
check "client_accounts: backslash in a password stays" yes "$(in_sasldb 'back\slash')"

fresh; config client_accounts $'lobby\n'; load
if [ "$RC" -ne 0 ] && printf '%s\n' "$ERR" | grep -q saslpasswd2; then
    check "client_accounts: an account without a password stops the boot" ok ok
else
    check "client_accounts: an account without a password stops the boot" "saslpasswd2 error" "exit $RC, $ERR"
fi

fresh; config client_accounts $'gone pw-gone\n'; load; config client_accounts $'# gone\n'; load
check "client_accounts: a restart forgets a removed account" no "$(sasldb_exists)"
fresh; config client_accounts $'gone pw-gone\n'; load; rm /config/client_accounts; load
check "client_accounts: a restart without the file drops the sasldb" no "$(sasldb_exists)"

# ----------------------------------------------------------- trusted_networks
fresh; load
accepted "trusted_networks missing"
check "trusted_networks missing: empty mynetworks part" "" "$MYNETWORKS"
logged "trusted_networks missing: count" "Loaded 0 trusted network(s)."

fresh; config trusted_networks ''; load
check "trusted_networks empty: empty mynetworks part" "" "$MYNETWORKS"
logged "trusted_networks empty: count" "Loaded 0 trusted network(s)."

fresh; config trusted_networks $'# only a comment\n\n   # another\n'; load
accepted "trusted_networks comment-only"
check "trusted_networks comment-only: empty mynetworks part" "" "$MYNETWORKS"
logged "trusted_networks comment-only: count" "Loaded 0 trusted network(s)."

fresh; config trusted_networks $'# heading\n192.0.2.1\n10.0.0.0/8      # subnet\n192.168.1.5/32#tight\n  172.16.0.0/12\n2001:db8::1\n2001:db8::/32 # six\n\n'; load
accepted "trusted_networks"
check "trusted_networks: comments gone, IPv6 in brackets" \
    " 192.0.2.1 10.0.0.0/8 192.168.1.5/32 172.16.0.0/12 [2001:db8::1] [2001:db8::]/32" "$MYNETWORKS"
logged "trusted_networks: count" "Loaded 6 trusted network(s)."

fresh; config client_accounts $'lobby pw-lobby\n'; config trusted_networks $'192.0.2.1\n'; load
check "trusted_networks: accounts leave the printed value alone" " 192.0.2.1" "$MYNETWORKS"

fresh; config trusted_networks $'\xef\xbb\xbf192.0.2.1\n'; load
accepted "trusted_networks with a BOM"
check "trusted_networks with a BOM: the address is intact" " 192.0.2.1" "$MYNETWORKS"

fresh; config trusted_networks $'# heading\r\n192.0.2.1\r\n\r\n10.0.0.0/8 # subnet\r\n2001:db8::/32\r\n'; load
accepted "trusted_networks CRLF"
check "trusted_networks CRLF: no CR" " 192.0.2.1 10.0.0.0/8 [2001:db8::]/32" "$MYNETWORKS"

fresh; config trusted_networks $'192.0.2.1\r # CR before the comment\n'; load
check "trusted_networks: a CR before a comment is dropped too" " 192.0.2.1" "$MYNETWORKS"

fresh; config trusted_networks $'192.0.2.1\n10.0.0.0/8 # subnet'; load
accepted "trusted_networks without final newline"
check "trusted_networks without final newline: last entry kept" " 192.0.2.1 10.0.0.0/8" "$MYNETWORKS"

BAD="FATAL: /config/trusted_networks:"
fresh; config trusted_networks $'192.0.2.1 192.0.2.2\n'; load
refused "trusted_networks: extra field" "$BAD expected one IP or CIDR per line, got '192.0.2.1 192.0.2.2'"
fresh; config trusted_networks $'192.0.2.1 192.0.2.2 # note\r\n'; load
refused "trusted_networks: extra field, comment and CR stripped" "$BAD expected one IP or CIDR per line, got '192.0.2.1 192.0.2.2'"
fresh; config trusted_networks $'printer.example.com\n'; load
refused "trusted_networks: a name" "$BAD 'printer.example.com' is not an IP or CIDR"
fresh; config trusted_networks $'192.0.2\n'; load
refused "trusted_networks: too few octets" "$BAD '192.0.2' is not an IP or CIDR"
fresh; config trusted_networks $'printer.example.com\r\n'; load
refused "trusted_networks: a name, CRLF" "$BAD 'printer.example.com' is not an IP or CIDR"
fresh; config trusted_networks $'0.0.0.0/0\n'; load
refused "trusted_networks: IPv4 /0" "$BAD '0.0.0.0/0' would trust every address (open relay)"
fresh; config trusted_networks $'10.0.0.0/0 # everything\n'; load
refused "trusted_networks: any /0" "$BAD '10.0.0.0/0' would trust every address (open relay)"
fresh; config trusted_networks $'::/0\n'; load
refused "trusted_networks: IPv6 /0" "$BAD '::/0' would trust every address (open relay)"
fresh; config trusted_networks $'0.0.0.0/00
'; load
refused "trusted_networks: IPv4 /00, which Postfix reads as /0" "$BAD '0.0.0.0/00' would trust every address (open relay)"
fresh; config trusted_networks $'::/000
'; load
refused "trusted_networks: IPv6 /000" "$BAD '::/000' would trust every address (open relay)"
fresh; config trusted_networks $'10.0.0.0/10
'; load
check "trusted_networks: a prefix ending in 0 is fine" "exit 0" "exit $RC"
fresh; config trusted_networks $'192.168.10.21/24\n'; load
refused_like "trusted_networks: CIDR with host bits" "$BAD invalid entry '192\.168\.10\.21/24': .*(warning|fatal).*"
fresh; config trusted_networks $'999.1.1.1\n'; load
refused_like "trusted_networks: bad IP" "$BAD invalid entry '999\.1\.1\.1': .*(warning|fatal).*"
fresh; config trusted_networks $'192.0.2.1/33\n'; load
refused_like "trusted_networks: prefix too long" "$BAD invalid entry '192\.0\.2\.1/33': .*(warning|fatal).*"
fresh; config trusted_networks $'2001:zz8::1\n'; load
refused_like "trusted_networks: bad IPv6" "$BAD invalid entry '2001:zz8::1': .*(warning|fatal).*"
fresh; config trusted_networks $'192.0.2.1\nnope'; load
refused "trusted_networks: a bad last line without newline" "$BAD 'nope' is not an IP or CIDR"

# ------------------------------------------------------------- client_senders
MAPPED_ALLOWED=$'printers@example.com\nscanner@example.com\nlobby@example.com\n'
RESTRICTIONS="check_client_access cidr:$POSTFIX/client_sender_filter.cidr, check_sasl_access hash:$POSTFIX/client_sender_filter_accounts, check_client_access cidr:$POSTFIX/client_sender_accept.cidr, check_sasl_access hash:$POSTFIX/client_sender_accept_accounts, check_sender_access hash:$POSTFIX/allowed_senders, reject"

fresh; load
accepted "client_senders missing"
tables_absent "client_senders missing: no tables"
check "client_senders missing: policy untouched" "$DEFAULT_RESTRICTIONS" "$(postconf -h smtpd_sender_restrictions)"
not_logged "client_senders missing: no count logged" 'client sender mapping'

fresh; config client_senders ''; load
accepted "client_senders empty"
tables_absent "client_senders empty: no tables"
check "client_senders empty: policy untouched" "$DEFAULT_RESTRICTIONS" "$(postconf -h smtpd_sender_restrictions)"

fresh; config client_senders $'# only a comment\n\n'; load
accepted "client_senders comment-only"
tables_absent "client_senders comment-only: no tables"
check "client_senders comment-only: policy untouched" "$DEFAULT_RESTRICTIONS" "$(postconf -h smtpd_sender_restrictions)"
not_logged "client_senders comment-only: no count logged" 'client sender mapping'

fresh; config client_senders $'# only a comment\r\n\r\n'; load
accepted "client_senders comment-only, CRLF"
tables_absent "client_senders comment-only, CRLF: no tables"

fresh
config allowed_senders "$MAPPED_ALLOWED"
config client_accounts $'printer-lobby pw-lobby\n'
config client_senders $'# heading\n192.0.2.21    Scanner@Example.COM\n\n  10.20.30.0/28\tscanner@example.com\n2001:db8::1 lobby@example.com\nprinter-lobby lobby@example.com\n'
load
accepted "client_senders"
check "client_senders: IP filter table" \
    $'192.0.2.21 FILTER sender-rewrite:scanner@example.com\n10.20.30.0/28 FILTER sender-rewrite:scanner@example.com\n2001:db8::1 FILTER sender-rewrite:lobby@example.com' \
    "$(table client_sender_filter.cidr)"
check "client_senders: IP accept table" $'192.0.2.21 OK\n10.20.30.0/28 OK\n2001:db8::1 OK' "$(table client_sender_accept.cidr)"
check "client_senders: account filter table, login seen as user@hostname" \
    "printer-lobby@mailrelay.test FILTER sender-rewrite:lobby@example.com" "$(table client_sender_filter_accounts)"
check "client_senders: account accept table" "printer-lobby@mailrelay.test OK" "$(table client_sender_accept_accounts)"
check "client_senders: postmap finds an IP" "FILTER sender-rewrite:scanner@example.com" \
    "$(postmap -q 192.0.2.21 cidr:$POSTFIX/client_sender_filter.cidr)"
check "client_senders: postmap finds an IP in a network" "FILTER sender-rewrite:scanner@example.com" \
    "$(postmap -q 10.20.30.5 cidr:$POSTFIX/client_sender_filter.cidr)"
check "client_senders: postmap finds an account" "FILTER sender-rewrite:lobby@example.com" \
    "$(postmap -q printer-lobby@mailrelay.test hash:$POSTFIX/client_sender_filter_accounts)"
check "client_senders: postmap accepts an account" "OK" \
    "$(postmap -q printer-lobby@mailrelay.test hash:$POSTFIX/client_sender_accept_accounts)"
# the order is the rule "account beats IP": on a double match the last FILTER wins
check "client_senders: exact sender policy, account filter after IP filter" \
    "$RESTRICTIONS" "$(postconf -h smtpd_sender_restrictions)"
check "client_senders: one pipe call per message" "1000" "$(postconf -h sender-rewrite_destination_recipient_limit)"
logged "client_senders: count" "Loaded 4 client sender mapping(s)."

fresh
config allowed_senders "$MAPPED_ALLOWED"
config client_senders $'192.0.2.21 scanner@example.com\n'
load
check "client_senders with IPs only: empty account tables" "" "$(table client_sender_filter_accounts)"
check "client_senders with IPs only: account tables built" yes "$(if [ -f "$POSTFIX/client_sender_filter_accounts.db" ]; then echo yes; else echo no; fi)"
check "client_senders with IPs only: same policy" "$RESTRICTIONS" "$(postconf -h smtpd_sender_restrictions)"

fresh
config allowed_senders $'# whitelist\r\nprinters@example.com\r\nLobby@example.com\r\n'
config client_accounts $'# accounts\r\nprinter-lobby pw-lobby\r\n'
config client_senders $'# mappings\r\n192.0.2.21 lobby@example.com\r\n\r\nprinter-lobby lobby@example.com\r\n'
config trusted_networks $'# networks\r\n192.0.2.21\r\n'
load
accepted "CRLF in every file"
check "client_senders CRLF: no CR in the IP table" "192.0.2.21 FILTER sender-rewrite:lobby@example.com" "$(table client_sender_filter.cidr)"
check "client_senders CRLF: no CR in the account table" \
    "printer-lobby@mailrelay.test FILTER sender-rewrite:lobby@example.com" "$(table client_sender_filter_accounts)"
logged "client_senders CRLF: count" "Loaded 2 client sender mapping(s)."

fresh
config allowed_senders $'printers@example.com\nlobby@example.com'
config client_accounts $'other pw-other\nprinter-lobby pw-lobby'
config client_senders $'192.0.2.21 lobby@example.com\nprinter-lobby lobby@example.com'
config trusted_networks '192.0.2.21'
load
accepted "no final newline in any file"
check "client_senders without final newline: last mapping kept" \
    "printer-lobby@mailrelay.test FILTER sender-rewrite:lobby@example.com" "$(table client_sender_filter_accounts)"
logged "client_senders without final newline: count" "Loaded 2 client sender mapping(s)."

BAD="FATAL: /config/client_senders:"
fresh; config allowed_senders "$MAPPED_ALLOWED"; config client_senders $'192.0.2.21\n'; load
refused "client_senders: no mailbox" "$BAD expected '<ip-or-cidr|account> <mailbox>' for '192.0.2.21'"
fresh; config allowed_senders "$MAPPED_ALLOWED"; config client_senders $'192.0.2.21\r\nnext lobby@example.com\n'; load
refused "client_senders: no mailbox, CRLF" "$BAD expected '<ip-or-cidr|account> <mailbox>' for '192.0.2.21'"
fresh; config allowed_senders "$MAPPED_ALLOWED"; config client_senders $'192.0.2.21 lobby@example.com extra\n'; load
refused "client_senders: extra field" "$BAD expected '<ip-or-cidr|account> <mailbox>' for '192.0.2.21'"
fresh; config allowed_senders "$MAPPED_ALLOWED"; config client_senders $'192.0.2.21 lobby@example.com # note\n'; load
refused "client_senders: no inline comments" "$BAD expected '<ip-or-cidr|account> <mailbox>' for '192.0.2.21'"
fresh; config allowed_senders "$MAPPED_ALLOWED"; config client_senders $'192.0.2.21 not-a-mailbox\n'; load
refused "client_senders: not a mailbox" "$BAD 'not-a-mailbox' is not a mailbox address"
fresh; config allowed_senders "$MAPPED_ALLOWED"; config client_senders $'192.0.2.21 not-listed@example.com\n'; load
refused "client_senders: mailbox not in allowed_senders" "$BAD 'not-listed@example.com' (for '192.0.2.21') is neither in allowed_senders nor routed"
fresh; config allowed_senders "$MAPPED_ALLOWED"; config client_senders $'printer-typo lobby@example.com\n'; load
refused "client_senders: account without client_accounts" "$BAD account 'printer-typo' is not in client_accounts"
fresh; config allowed_senders "$MAPPED_ALLOWED"; config client_accounts $'printer-lobby pw\n'; config client_senders $'printer-typo lobby@example.com\n'; load
refused "client_senders: account not in client_accounts" "$BAD account 'printer-typo' is not in client_accounts"
fresh; config allowed_senders "$MAPPED_ALLOWED"; config client_accounts $'other printer-lobby\n'; config client_senders $'printer-lobby lobby@example.com\n'; load
refused "client_senders: a password is no account" "$BAD account 'printer-lobby' is not in client_accounts"
fresh; config allowed_senders "$MAPPED_ALLOWED"; config client_accounts $'other pw\n#printer-lobby pw\n'; config client_senders $'printer-lobby lobby@example.com\n'; load
refused "client_senders: a commented account is no account" "$BAD account 'printer-lobby' is not in client_accounts"
fresh; config allowed_senders "$MAPPED_ALLOWED"; config client_senders $'999.1.1.1 lobby@example.com\n'; load
refused_like "client_senders: bad IP" "$BAD invalid IP entry: .*(warning|fatal).*"
fresh; config allowed_senders "$MAPPED_ALLOWED"; config client_senders $'192.168.10.21/24 lobby@example.com\n'; load
refused_like "client_senders: CIDR with host bits" "$BAD invalid IP entry: .*(warning|fatal).*"
fresh; config allowed_senders "$MAPPED_ALLOWED"; config client_senders $'2001:zz8::1 lobby@example.com\n'; load
refused_like "client_senders: bad IPv6" "$BAD invalid IP entry: .*(warning|fatal).*"

# -------------------------------------------------------------- sender_routes
ROUTES=/etc/postfix-relay/sender_routes
ROUTE_ALLOWED=$'printers@example.com\nlobby@example.com\n'
routes_absent() { # routes_absent <name>
    check "$1" "" "$(ls "$POSTFIX"/sender_route_* "$ROUTES" 2>/dev/null)"
}

fresh; load
routes_absent "sender_routes missing: no tables, no routes file"
not_logged "sender_routes missing: no count logged" 'sender route'
check "sender_routes missing: no rewrite transport limit" "" "$(postconf -nh address-rewrite_destination_recipient_limit 2>/dev/null)"

fresh; config sender_routes $'# only a comment\r\n\r\n'; load
accepted "sender_routes comment-only"
routes_absent "sender_routes comment-only: no tables, no routes file"
check "sender_routes comment-only: policy untouched" "$DEFAULT_RESTRICTIONS" "$(postconf -h smtpd_sender_restrictions)"

fresh
config allowed_senders "$ROUTE_ALLOWED"
config sender_routes $'# heading\nREPORTS@example.com   via   Relay@Example.com\n\n  parts@example.com\tvia relay@example.com\nerp@supplier.example rewrite Erp@example.com via relay@example.com\r\nold@supplier.example rewrite printers@example.com\n'
load
accepted "sender_routes"
check "sender_routes: rewrites in the filter table, lowercased" \
    $'erp@supplier.example FILTER address-rewrite:erp@example.com\nold@supplier.example FILTER address-rewrite:printers@example.com' \
    "$(table sender_route_filter)"
check "sender_routes: every address in the accept table" \
    $'reports@example.com OK\nparts@example.com OK\nerp@supplier.example OK\nold@supplier.example OK' "$(table sender_route_accept)"
check "sender_routes: routes by final envelope sender, a rewrite by its target" \
    $'erp@example.com relay@example.com\nparts@example.com relay@example.com\nreports@example.com relay@example.com' "$(cat "$ROUTES")"
check "sender_routes: graph-send.sh, running as nobody, can read the routes" "644" "$(stat -c %a "$ROUTES")"
check "sender_routes: postmap finds a rewrite, whatever its case" "FILTER address-rewrite:erp@example.com" \
    "$(postmap -q ERP@supplier.example hash:$POSTFIX/sender_route_filter)"
check "sender_routes: a routed address has no rewrite" "" "$(postmap -q reports@example.com hash:$POSTFIX/sender_route_filter)"
check "sender_routes: postmap accepts a routed address" "OK" "$(postmap -q reports@example.com hash:$POSTFIX/sender_route_accept)"
check "sender_routes: only whole addresses match" "" "$(postmap -q other@supplier.example hash:$POSTFIX/sender_route_accept)"
check "sender_routes: exact sender policy" \
    "check_sender_access hash:$POSTFIX/sender_route_filter, check_sender_access hash:$POSTFIX/sender_route_accept, check_sender_access hash:$POSTFIX/allowed_senders, reject" \
    "$(postconf -h smtpd_sender_restrictions)"
check "sender_routes: one pipe call per message" "1000" "$(postconf -h address-rewrite_destination_recipient_limit)"
logged "sender_routes: count" "Loaded 4 sender route(s)."
check "sender_routes: a listed address joins no other table" "" "$(postmap -q reports@example.com hash:$POSTFIX/allowed_senders)"

fresh; config sender_routes $'reports@example.com via relay@example.com\n'; load
accepted "sender_routes with routes only"
check "sender_routes with routes only: empty filter table, same policy" \
    "|check_sender_access hash:$POSTFIX/sender_route_filter, check_sender_access hash:$POSTFIX/sender_route_accept, check_sender_access hash:$POSTFIX/allowed_senders, reject" \
    "$(table sender_route_filter)|$(postconf -h smtpd_sender_restrictions)"
check "sender_routes with routes only: no rewrite transport limit" "" "$(postconf -nh address-rewrite_destination_recipient_limit 2>/dev/null)"

fresh; config sender_routes $'erp@example.com via relay@example.com\nerp@supplier.example rewrite erp@example.com\n'; load
accepted "sender_routes: a rewrite to an address routed on its own line"
check "sender_routes: that address keeps its route" "erp@example.com relay@example.com" "$(cat "$ROUTES")"
fresh; config sender_routes $'erp@example.com via relay@example.com\nerp@supplier.example rewrite erp@example.com via relay@example.com\n'; load
accepted "sender_routes: the same route twice"

# with client_senders the address filter goes first, so a client's FILTER wins
fresh
config allowed_senders "$ROUTE_ALLOWED"
config client_accounts $'printer-lobby pw-lobby\n'
config client_senders $'printer-lobby reports@example.com\n'
config sender_routes $'reports@example.com via relay@example.com\nerp@supplier.example rewrite printers@example.com\n'
load
accepted "sender_routes with client_senders, mapped to a routed address"
check "sender_routes with client_senders: exact sender policy, address filter first" \
    "check_sender_access hash:$POSTFIX/sender_route_filter, check_client_access cidr:$POSTFIX/client_sender_filter.cidr, check_sasl_access hash:$POSTFIX/client_sender_filter_accounts, check_client_access cidr:$POSTFIX/client_sender_accept.cidr, check_sasl_access hash:$POSTFIX/client_sender_accept_accounts, check_sender_access hash:$POSTFIX/sender_route_accept, check_sender_access hash:$POSTFIX/allowed_senders, reject" \
    "$(postconf -h smtpd_sender_restrictions)"
check "sender_routes with client_senders: every transport limited" "1000 1000" \
    "$(postconf -h sender-rewrite_destination_recipient_limit address-rewrite_destination_recipient_limit | tr '\n' ' ' | sed 's/ $//')"

fresh; config sender_routes "${BOM}reports@example.com via relay@example.com"; load
check "sender_routes with a BOM and no final newline" "reports@example.com relay@example.com" "$(cat "$ROUTES")"

fresh; config sender_routes $'reports@example.com via relay@example.com\n'; load; config sender_routes $'# gone\n'; load
check "sender_routes: a restart forgets removed routes" "" "$(ls "$ROUTES" 2>/dev/null)"

BAD="FATAL: /config/sender_routes:"
FORMAT="expected '<address> via <mailbox>', '<address> connector', '<address> rewrite <new-address>' or '<address> rewrite <new-address> via <mailbox>'"
for line in 'reports@example.com' 'reports@example.com relay@example.com' 'reports@example.com via' \
    'reports@example.com via relay@example.com extra' 'reports@example.com via relay@example.com # note' \
    'reports@example.com rewrite' 'reports@example.com via relay@example.com rewrite printers@example.com' \
    'reports@example.com rewrite printers@example.com via' 'reports@example.com rewrite printers@example.com via relay@example.com extra' \
    'reports@example.com VIA relay@example.com' 'reports@example.com connector relay@example.com' 'reports@example.com connector extra'; do
    fresh; config sender_routes "$line"$'\n'; load
    refused "sender_routes: bad line '$line'" "$BAD $FORMAT for 'reports@example.com'"
done
fresh; config sender_routes $'example.com via relay@example.com\n'; load
refused "sender_routes: a domain is no address" "$BAD 'example.com' is not a mail address"
fresh; config sender_routes $'reports@example.com via relay\n'; load
refused "sender_routes: a via that is no mailbox" "$BAD 'relay' is not a mail address"
fresh; config sender_routes $'erp@supplier.example rewrite erp\n'; load
refused "sender_routes: a rewrite that is no address" "$BAD 'erp' is not a mail address"
fresh; config sender_routes $'reports@example.com via relay@example.com\nREPORTS@example.com via other@example.com\n'; load
refused "sender_routes: an address twice, whatever its case" "$BAD 'reports@example.com' is listed twice"
fresh; config sender_routes $'erp@supplier.example rewrite ERP@supplier.example via relay@example.com\n'; load
refused "sender_routes: rewritten to itself" "$BAD 'erp@supplier.example' is rewritten to itself"
fresh; config sender_routes $'a@supplier.example rewrite b@supplier.example via relay@example.com\nb@supplier.example rewrite printers@example.com\n'; load
refused "sender_routes: rewritten to a rewritten address" "$BAD 'a@supplier.example' is rewritten to 'b@supplier.example', which is rewritten itself"
fresh; config sender_routes $'erp@supplier.example rewrite erp@example.com\n'; load
refused "sender_routes: rewrite target neither allowed nor routed" "$BAD 'erp@example.com' (for 'erp@supplier.example') is neither in allowed_senders nor routed"
fresh; config sender_routes $'erp@example.com via relay@example.com\nerp@supplier.example rewrite erp@example.com via other@example.com\n'; load
refused "sender_routes: two routes for one address" "$BAD 'erp@example.com' is routed via both 'relay@example.com' and 'other@example.com'"
fresh; config client_senders $'192.0.2.21 erp@supplier.example\n'; config sender_routes $'erp@supplier.example rewrite printers@example.com\n'; load
refused "sender_routes: a rewritten address is no client mailbox" "FATAL: /config/client_senders: 'erp@supplier.example' (for '192.0.2.21') is neither in allowed_senders nor routed"
fresh; config sender_routes $'reports@example.com via relay@example.com\nbad line\n'; load
refused "sender_routes: a bad line leaves no routes file behind" "$BAD $FORMAT for 'bad'"
check "sender_routes: no routes file after a FATAL" "" "$(ls "$ROUTES" 2>/dev/null)"

# ------------------------------------------------------------------ connector
CONNECTOR_ROUTES=$'Reports@example.com connector\nalerts@example.com\tconnector\nerp@supplier.example connector\nparts@example.com via relay@example.com\n'
transport_map() { postconf -nh sender_dependent_default_transport_maps 2>/dev/null; }
connector_param() { postconf -Ph "connector/unix/$1" 2>/dev/null; } # connector_param <name>

fresh; config sender_routes "$CONNECTOR_ROUTES"; export CONNECTOR_HOST=MX.Example.com; load
accepted "connector"
check "connector: sender table, lowercased and sorted" \
    $'alerts@example.com connector:[mx.example.com]:25\nerp@supplier.example connector:[mx.example.com]:25\nreports@example.com connector:[mx.example.com]:25' \
    "$(cat "$POSTFIX/sender_transport")"
check "connector: postmap finds a sender, whatever its case" "connector:[mx.example.com]:25" \
    "$(postmap -q REPORTS@example.com hash:$POSTFIX/sender_transport)"
check "connector: a bounce (null sender) keeps the default transport" "" \
    "$(postmap -q '<>' hash:$POSTFIX/sender_transport)"
check "connector: a via address is no connector sender" "" "$(postmap -q parts@example.com hash:$POSTFIX/sender_transport)"
check "connector: the sender-dependent map is set" "hash:$POSTFIX/sender_transport" "$(transport_map)"
check "connector: connector senders are accepted at MAIL FROM" "OK" "$(postmap -q alerts@example.com hash:$POSTFIX/sender_route_accept)"
check "connector: graph-send gets no route for them" "parts@example.com relay@example.com" "$(cat "$ROUTES")"
check "connector: no client certificate by default" "" "$(connector_param smtp_tls_cert_file)"
check "connector: the system CA bundle by default" "/etc/ssl/certs/ca-certificates.crt" "$(connector_param smtp_tls_CAfile)"
check "connector: TLS with a verified certificate" "verify" "$(connector_param smtp_tls_security_level)"
check "connector: no SASL" "no" "$(connector_param smtp_sasl_auth_enable)"
check "connector: IPv4 first" "ipv4" "$(connector_param smtp_address_preference)"
logged "connector: logged" "Connector: 3 sender(s) go by SMTP to [mx.example.com]:25."

fresh; config sender_routes "$CONNECTOR_ROUTES"
export CONNECTOR_HOST=mx.example.com CONNECTOR_PORT=2525 CONNECTOR_CLIENT_CERT=yes CONNECTOR_CA_FILE=/etc/ssl/certs/ca-certificates.crt
load
accepted "connector with every setting"
check "connector: another port" "connector:[mx.example.com]:2525" "$(postmap -q alerts@example.com hash:$POSTFIX/sender_transport)"
check "connector: the relay's certificate as client certificate" "/etc/postfix/cert.pem /etc/postfix/key.pem" \
    "$(connector_param smtp_tls_cert_file) $(connector_param smtp_tls_key_file)"
check "connector: another CA file" "/etc/ssl/certs/ca-certificates.crt" "$(connector_param smtp_tls_CAfile)"

fresh; config sender_routes $'parts@example.com via relay@example.com\n'; export CONNECTOR_HOST=mx.example.com; load
accepted "connector host without connector senders"
check "connector host without connector senders: no map" "" "$(transport_map)"
check "connector host without connector senders: no table" "" "$(ls "$POSTFIX"/sender_transport* 2>/dev/null)"

fresh; config sender_routes $'erp@example.com connector\nerp@supplier.example rewrite erp@example.com\n'; export CONNECTOR_HOST=mx.example.com; load
accepted "connector: a rewrite to a connector sender"
check "connector: the rewrite target goes by the connector" "connector:[mx.example.com]:25" \
    "$(postmap -q erp@example.com hash:$POSTFIX/sender_transport)"
fresh; config client_senders $'192.0.2.21 alerts@example.com\n'; config sender_routes $'alerts@example.com connector\n'
export CONNECTOR_HOST=mx.example.com; load
accepted "connector: a client mapped to a connector sender"

fresh; config sender_routes $'alerts@example.com connector\n'; load
refused "connector: no CONNECTOR_HOST" "$BAD connector routes need CONNECTOR_HOST, the tenant's MX host"
check "connector: no map after a FATAL" "" "$(transport_map)"
fresh; config sender_routes $'alerts@example.com connector\n'; export CONNECTOR_HOST=smtp://mx.example.com; load
refused "connector: a host that is no host name" "FATAL: CONNECTOR_HOST must be a host name, not 'smtp://mx.example.com'"
for port in abc 0 70000 ''; do
    fresh; config sender_routes $'alerts@example.com connector\n'; export CONNECTOR_HOST=mx.example.com CONNECTOR_PORT=$port; load
    if [ -z "$port" ]; then
        accepted "connector: an empty port means 25"
    else
        refused "connector: port '$port'" "FATAL: CONNECTOR_PORT must be a port number, not '$port'"
    fi
done
fresh; config sender_routes $'alerts@example.com connector\n'; export CONNECTOR_HOST=mx.example.com CONNECTOR_CLIENT_CERT=maybe; load
refused "connector: an unknown client certificate setting" "FATAL: CONNECTOR_CLIENT_CERT must be yes or no, not 'maybe'"
fresh; config sender_routes $'alerts@example.com connector\n'; export CONNECTOR_HOST=mx.example.com CONNECTOR_CA_FILE=/nowhere.pem; load
refused "connector: a missing CA file" "FATAL: CONNECTOR_CA_FILE '/nowhere.pem' does not exist"
fresh; config sender_routes $'erp@example.com connector\nerp@supplier.example rewrite erp@example.com via relay@example.com\n'
export CONNECTOR_HOST=mx.example.com; load
refused "connector: connector and via for one address" "$BAD 'erp@example.com' is sent both by the connector and via 'relay@example.com'"
fresh

# ------------------------------------------------------------- the interface
fresh; mkdir /tmp/elsewhere; printf 'one@example.com\n' > /tmp/elsewhere/allowed_senders; load /tmp/elsewhere
check "the config directory is an argument" "one@example.com OK" "$(table allowed_senders)"
rm /tmp/elsewhere/allowed_senders; load /tmp/elsewhere
refused "a FATAL names the directory it was given" "FATAL: /tmp/elsewhere/allowed_senders is missing or empty - no sender would be allowed."

for value in printers@example.com A.b_c%d+e-f@Sub.Example-1.com; do
    "$MODULE" is-mailbox "$value"
    check "is-mailbox accepts $value" 0 "$?"
done
for value in '' printers example.com @example.com printers@ 'a b@example.com' 'a@b@c.com' $'a@b.com\n'; do
    "$MODULE" is-mailbox "$value"
    RC=$?
    check "is-mailbox refuses $(printf '%q' "$value")" 1 "$RC"
done

# ------------------------------------------------------- blocked_recipients
lookup() { postmap -q "$1" "hash:$POSTFIX/blocked_recipients"; }
BLOCK_TEXT="blocked by the relay (config/blocked_recipients)"

fresh; load
check "blocked_recipients: no file, an empty table" "" "$(table blocked_recipients)"
check "blocked_recipients: no file, the table is built" yes "$([ -e "$POSTFIX/blocked_recipients.db" ] && echo yes)"
not_logged "blocked_recipients: no file, nothing logged" "blocked recipient"

fresh; config blocked_recipients $'# who never gets mail\nOrders@Example.NET\r\nhold@example.net hold   # until the customer answers\nexample.com DISCARD\nexplicit@example.org reject\n'
load
check "blocked_recipients: loads" 0 "$RC"
check "blocked_recipients: default action is a 550" "550 5.7.1 $BLOCK_TEXT" "$(lookup orders@example.net)"
check "blocked_recipients: keys are lowercased" "550 5.7.1 $BLOCK_TEXT" "$(lookup ORDERS@EXAMPLE.NET)"
check "blocked_recipients: explicit reject" "550 5.7.1 $BLOCK_TEXT" "$(lookup explicit@example.org)"
check "blocked_recipients: hold" "HOLD $BLOCK_TEXT" "$(lookup hold@example.net)"
check "blocked_recipients: a domain, action in capitals" "DISCARD $BLOCK_TEXT" "$(lookup example.com)"
check "blocked_recipients: another address at a listed address's domain is free" "" "$(lookup other@example.net)"
logged "blocked_recipients: logged" "Loaded 4 blocked recipient(s): 2 reject, 1 hold, 1 discard."

fresh; config blocked_recipients $'orders@example.net hold now\n'; load
refused "blocked_recipients: extra field" "FATAL: /config/blocked_recipients: expected '<address-or-domain> [reject|hold|discard]', got 'orders@example.net hold now'"
fresh; config blocked_recipients $'orders@example.net bounce\n'; load
refused "blocked_recipients: unknown action" "FATAL: /config/blocked_recipients: unknown action 'bounce' for 'orders@example.net', expected reject, hold or discard"
for value in orders 'orders@' '@example.net' 'a@b@example.net' localhost '*.example.net' 10.0.0.1/8; do
    fresh; config blocked_recipients "$value"$'\n'; load
    refused "blocked_recipients: refuses '$value'" "FATAL: /config/blocked_recipients: '$value' is neither an address nor a domain"
done
fresh; config blocked_recipients $'orders@example.net\nORDERS@example.net hold\n'; load
refused "blocked_recipients: listed twice" "FATAL: /config/blocked_recipients: 'orders@example.net' is listed twice"
fresh

fresh; config blocked_recipients $'example.net hold\nexample.com discard\nexample.org\nheld@example.org hold\n'; load
logged "blocked_recipients: a whole domain on hold is warned about" \
    "WARNING: /config/blocked_recipients: 'example.net hold' applies to every address at example.net and its subdomains, without an error to the sender."
logged "blocked_recipients: a whole domain discarded is warned about" \
    "WARNING: /config/blocked_recipients: 'example.com discard' applies to every address at example.com and its subdomains, without an error to the sender."
not_logged "blocked_recipients: no warning for a rejected domain or a held address" "WARNING: .*'(example\.org|held@example\.org)"
fresh

# ------------------------------------------------------------- hold-expiry.sh
HOLD=/usr/local/bin/hold-expiry.sh
for pair in '=1209600' '14d=1209600' '12h=43200' '10m=600' '0=0' 'off=0' '007d=604800'; do
    value=${pair%%=*} expected=${pair#*=}
    check "hold-expiry: max-age '$value' is $expected seconds" "$expected" "$("$HOLD" max-age "$value" 2>&1)"
done
for value in 14 14D 1w 0d 0m -1d 14.5d 'd' '14 d' 1234567d; do
    RC=0; ERR=$("$HOLD" max-age "$value" 2>&1) || RC=$?
    refused "hold-expiry: max-age refuses '$value'" \
        "FATAL: HOLD_MAX_AGE must be a number with m, h or d (like 14d), or 0 or off, not '$value'."
done

# run, against a stub queue: three held messages and one deferred, "now" fixed
NOW=2000000000 DAY=86400
cat > /tmp/postqueue <<EOF
#!/bin/sh
cat <<'JSON'
{"queue_name": "hold", "queue_id": "OLD1", "arrival_time": $((NOW - 15*DAY)), "sender": "app@example.org", "recipients": [{"address": "orders@example.net"}]}
{"queue_name": "hold", "queue_id": "NEW1", "arrival_time": $((NOW - 2*DAY)), "sender": "app@example.org", "recipients": [{"address": "orders@example.net"}]}
{"queue_name": "hold", "queue_id": "NEW2", "arrival_time": $((NOW - 3*3600)), "sender": "", "recipients": [{"address": "orders@example.net"}, {"address": "b@example.net"}]}
{"queue_name": "deferred", "queue_id": "DEF1", "arrival_time": $((NOW - 30*DAY)), "sender": "app@example.org", "recipients": [{"address": "c@example.net"}]}
JSON
EOF
printf '#!/bin/sh\necho "$*" >> /tmp/postsuper.args\n' > /tmp/postsuper
chmod +x /tmp/postqueue /tmp/postsuper
expire() { # expire [HOLD_MAX_AGE]: one run, leaves OUT and the postsuper calls
    rm -f /tmp/postsuper.args
    OUT=$(POSTQUEUE=/tmp/postqueue POSTSUPER=/tmp/postsuper HOLD_EXPIRY_NOW=$NOW HOLD_MAX_AGE="${1-}" "$HOLD" run 2>&1)
    SUPER=$(cat /tmp/postsuper.args 2>/dev/null)
}
expire
check "hold-expiry: deletes only held mail older than 14d by default" "-d OLD1 hold" "$SUPER"
check "hold-expiry: logs the deletion, then what is still held" \
    "hold-expiry: deleted OLD1 from=<app@example.org> to=<orders@example.net> age=15d (HOLD_MAX_AGE=14d)
hold queue: 2 message(s), oldest 2d, by recipient: b@example.net=1 orders@example.net=2" "$OUT"
expire 1d
check "hold-expiry: a shorter HOLD_MAX_AGE deletes more" "-d OLD1 hold
-d NEW1 hold" "$SUPER"
check "hold-expiry: the summary counts each recipient" \
    "hold queue: 1 message(s), oldest 3h, by recipient: b@example.net=1 orders@example.net=1" "$(printf '%s\n' "$OUT" | tail -1)"
expire 2h
check "hold-expiry: a null sender is deleted as <>" \
    "hold-expiry: deleted NEW2 from=<> to=<orders@example.net>,<b@example.net> age=3h (HOLD_MAX_AGE=2h)" \
    "$(printf '%s\n' "$OUT" | grep NEW2)"
check "hold-expiry: nothing left, no summary" "" "$(printf '%s\n' "$OUT" | grep 'hold queue')"
expire off
check "hold-expiry: off deletes nothing" "" "$SUPER"
check "hold-expiry: off still summarises" "hold queue: 3 message(s), oldest 15d, by recipient: b@example.net=1 orders@example.net=3" "$OUT"
printf '#!/bin/sh\n' > /tmp/postqueue
expire
check "hold-expiry: an empty hold queue logs nothing" "" "$OUT"
rm -f /tmp/postqueue /tmp/postsuper /tmp/postsuper.args

# ------------------------------------------------------- MESSAGE_SIZE_LIMIT
for pair in '=52428800' '50M=52428800' '30M=31457280' '30m=31457280' '31457280=31457280' \
            '2048K=2097152' '1M=1048576' '150M=157286400' '030M=31457280'; do
    value=${pair%%=*} expected=${pair#*=}
    check "message-size '$value' is $expected bytes" "$expected" "$("$MODULE" message-size "$value" 2>&1)"
done
for value in 30 1023K 151M 157286401 30MB '30 M' 3.5M -1M 0 M abc 9999999999999M; do
    RC=0; ERR=$("$MODULE" message-size "$value" 2>&1) || RC=$?
    refused_like "message-size refuses '$value'" "FATAL: MESSAGE_SIZE_LIMIT .*"
done

# the rendered main.cf follows it, and graph mode's bounce_size_limit with it
fresh
MESSAGE_SIZE_LIMIT=$("$MODULE" message-size 30M) envsubst '${MESSAGE_SIZE_LIMIT}' \
    < /usr/local/share/postfix-relay/main.cf.tmpl | grep '^message_size_limit' > /tmp/out
check "main.cf.tmpl renders MESSAGE_SIZE_LIMIT" "message_size_limit = 31457280" "$(cat /tmp/out)"
postconf -e message_size_limit=31457280
FAILURE_NOTICE_MAILBOX=notices@example.com FAILURE_NOTICE_SENDER=noreply@example.com FAILURE_NOTICE_ATTACH_MESSAGE=yes \
    /usr/local/bin/outbound-graph.sh setup >/dev/null 2>&1
check "bounce_size_limit follows message_size_limit" 31457280 "$(postconf -h bounce_size_limit)"

# outbound-graph.sh shares the rule, and it still decides there
fresh
FAILURE_NOTICE_MAILBOX=not-a-mailbox FAILURE_NOTICE_SENDER=noreply@example.com /usr/local/bin/outbound-graph.sh setup >/dev/null 2>/tmp/err
RC=$?; ERR=$(cat /tmp/err)
refused "outbound-graph refuses a malformed notice mailbox" "FATAL: set FAILURE_NOTICE_MAILBOX and FAILURE_NOTICE_SENDER together, as mailbox addresses"
fresh
FAILURE_NOTICE_MAILBOX=notices@example.com FAILURE_NOTICE_SENDER=noreply@example.com /usr/local/bin/outbound-graph.sh setup >/dev/null 2>/tmp/err
check "outbound-graph accepts well-formed notice mailboxes" 0 "$?"

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
