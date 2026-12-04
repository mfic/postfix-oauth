# Log lines: what makes up each outcome and event

Research for issue #12 (map #10). Researched 2026-12-04 against the relay at
`f70931c` (Postfix 3.10.13, from the `daemon started` line, on Debian trixie, from the `Dockerfile`).

The primary source is real `docker logs postfix-oauth-test-relay` output from the
smoke stacks. The Postfix manual pages and source are cited for behaviour the logs
alone don't show. Mocks stand in for Entra, Graph and the connector's MX. Every
mail address, host and domain below comes from the smoke fixtures, apart from
three replacements: Docker's random client names became `printer.example.net`,
Docker's 172.x addresses became `192.0.2.x`, and the first column (`docker logs -t`
time) was removed. **Unverified** marks anything not seen in a log.

## How the lines were collected

- `test/smoke.sh` copied to a scratch file outside the repo, with one change:
  `cleanup()` saves `docker logs -t` before it removes the stack. Sections run:
  graph, notice-attachment, bad-config, graph-mapped, graph-routes,
  graph-connector, certificates, smtp, smtp-mapped, letsencrypt.
- Five extra sections in the scratch copy covered outcomes the smoke test doesn't
  produce:
  - **extras-graph:** subject logging (`header_checks` with `INFO` and with
    `WARN`), RFC 2047 and raw 8-bit subjects, a local `sendmail` submission, each
    `NOQUEUE` case, `reject`/`hold`/`discard` as the first and as the second
    recipient, `postsuper -d` and `-H`, Graph 503/429/504/400/413/403, a missing
    token file, queue expiry, and a failed token fetch at boot.
  - **extras-nonotice:** a Graph bounce with no failure notice mailbox.
  - **extras-routes:** the `via` route, the `rewrite` route and a client mapping
    with subject logging, plus a rewrite whose re-injected copy Graph refuses.
  - **extras-smtp:** smtp mode with `relayhost` pointed at the mock MX instead of
    `smtp.office365.com`, so that real `postfix/smtp` sent, bounced and deferred
    lines exist.
  - **extras-verify:** the two settings proposed below
    (`smtpd_delay_open_until_valid_rcpt = no`, `always_add_missing_headers = yes`)
    and a 800-character subject.
- The `postconf -e` changes were made inside the running test container only.
  Nothing in the repo changed.
- Not observed: the real Microsoft 365 replies in smtp mode (no tenant), sasl-xoauth2
  failure lines, a startup FATAL from a running stack (seen only from the
  bad-config `compose run`), and the 14-day certificate warning from a real
  certificate (seen from Pebble's short-lived one).

## 1. Two kinds of line in the log

| Kind | Example | Timestamp | Source |
|---|---|---|---|
| Postfix, through `postlogd` | `Dec 04 13:15:40 mailrelay postfix/qmgr[536]: 3232441BA03: removed` | `Mon DD HH:MM:SS`, no year, no time zone | `maillog_file = /dev/stdout` (`postfix/main.cf.tmpl`) |
| Relay scripts, written straight to the container's stdout/stderr | `token-refresher: new access token, valid for 3600s` | **none** | `scripts/*.sh` `echo` |
| smtp mode only: busybox `syslogd` | `Dec  4 13:22:09 mailrelay syslog.info syslogd started: BusyBox v1.37.0` | `Mon _D HH:MM:SS` (space-padded day) | `scripts/outbound-smtp.sh` starts `busybox syslogd -n -O /proc/1/fd/1` for sasl-xoauth2 |

Script lines carry only Docker's own timestamp. Once the relay writes a log file
for the dashboard (map #10: "Data path"), whatever copies these lines into the file
must stamp them. Postfix lines have no year. The parser must take it from the file
or the clock, and handle the turn of the year.

The `postfix/<name>[pid]` tag tells the services apart: `smtpd` (port 25),
`submission/smtpd` (587), `cleanup`, `qmgr`, `pipe` (the `graph`, `sender-rewrite`
and `address-rewrite` transports), `smtp` (smtp mode), `connector/smtp`,
`bounce`, `pickup`, `postsuper`, `error`.

## 2. The raw lines for each outcome

The lines of one message are shown together. Plain TLS and `connect`/`disconnect`
lines are left out unless they matter. Subject lines (`info: header Subject:`)
appear only with the subject rule from section 4 enabled.

### Sent: graph mode

```
Dec 04 13:15:40 mailrelay postfix/smtpd[553]: 3232441BA03: client=localhost[127.0.0.1]
Dec 04 13:15:40 mailrelay postfix/cleanup[559]: 3232441BA03: info: header Subject: Monthly report from localhost[127.0.0.1]; from=<printers@example.com> to=<user@example.org> proto=ESMTP helo=<smoketest>
Dec 04 13:15:40 mailrelay postfix/cleanup[559]: 3232441BA03: message-id=<20261204131540.3232441BA03@mailrelay.test.local>
Dec 04 13:15:40 mailrelay postfix/qmgr[536]: 3232441BA03: from=<printers@example.com>, size=367, nrcpt=1 (queue active)
Dec 04 13:15:40 mailrelay postfix/pipe[561]: 3232441BA03: to=<user@example.org>, relay=graph, delay=0.12, delays=0.06/0.01/0/0.05, dsn=2.0.0, status=sent (delivered via graph service)
Dec 04 13:15:40 mailrelay postfix/qmgr[536]: 3232441BA03: removed
```

- One `to=` line per recipient, with the same queue ID, even though `graph-send.sh`
  makes a single Graph request (`graph_destination_recipient_limit = 1000` in
  `scripts/outbound-graph.sh`):
  ```
  Dec 04 13:16:08 mailrelay postfix/pipe[561]: 1C1C741FEB2: to=<hidden@example.org>, relay=graph, ..., dsn=2.0.0, status=sent (delivered via graph service)
  Dec 04 13:16:08 mailrelay postfix/pipe[561]: 1C1C741FEB2: to=<user@example.org>, relay=graph, ..., dsn=2.0.0, status=sent (delivered via graph service)
  ```
- From an authenticated client on 587, the `client=` line names the account:
  `8DDC741FF52: client=printer.example.net[192.0.2.10], sasl_method=PLAIN, sasl_username=printer-test@mailrelay.test.local`.
- A local `sendmail` submission starts with `pickup` instead of `smtpd`:
  `E31E141FEA7: uid=0 from=<printers@example.com>`. Its subject line ends in
  `from local; from=<...> to=<...>`, with no `proto=` or `helo=`.
- **A `via` sender route looks exactly the same** (`relay=graph`,
  `delivered via graph service`). The mailbox the message was posted as appears
  only when Graph refuses it (see the `erp@example.com via relay@example.com:`
  line below).

### Sent: smtp mode

Seen with `relayhost` pointed at the mock MX. In production the relay is
`smtp.office365.com[<ip>]:587`, and Microsoft's 250 text replaces
`250 2.0.0 queued as 1`. That text is **unverified**.

```
Dec 04 13:22:19 mailrelay postfix/qmgr[533]: 7E59241FF46: from=<printers@example.com>, size=362, nrcpt=1 (queue active)
Dec 04 13:22:19 mailrelay postfix/smtp[559]: 7E59241FF46: to=<user@example.org>, relay=mocksmtp[192.0.2.2]:25, delay=0.14, delays=0.01/0.02/0.1/0, dsn=2.0.0, status=sent (250 2.0.0 queued as 1)
```

### Sent: connector

```
Dec 04 13:32:02 mailrelay postfix/qmgr[525]: 4C57C423599: from=<alerts@example.com>, size=369, nrcpt=2 (queue active)
Dec 04 13:32:02 mailrelay postfix/connector/smtp[552]: Verified TLS connection established to mocksmtp[192.0.2.2]:25: TLSv1.3 with cipher TLS_AES_256_GCM_SHA384 (256/256 bits) key-exchange x25519 server-signature RSA-PSS (2048 bits) server-digest SHA256
Dec 04 13:32:02 mailrelay postfix/connector/smtp[552]: 4C57C423599: to=<hidden@example.org>, relay=mocksmtp[192.0.2.2]:25, delay=0.12, delays=0.01/0.01/0.09/0, dsn=2.0.0, status=sent (250 2.0.0 queued as 1)
Dec 04 13:32:02 mailrelay postfix/connector/smtp[552]: 4C57C423599: to=<user@example.org>, relay=mocksmtp[192.0.2.2]:25, delay=0.12, delays=0.01/0.01/0.09/0, dsn=2.0.0, status=sent (250 2.0.0 queued as 1)
```

The `connector/smtp` tag tells it apart from smtp mode (`syslog_name=postfix/connector`
in `postfix/master.cf`). The `Verified TLS` line carries no queue ID.

### Waiting to retry (`status=deferred`)

All of these keep the message in the queue. The same queue ID later ends in
`status=sent`, `bounced` or `expired`.

```
Dec 04 13:17:34 mailrelay postfix/pipe[845]: DB5E341FEC3: to=<user@example.org>, relay=graph, delay=0.05, delays=0.01/0/0/0.04, dsn=4.3.0, status=deferred (temporary failure. Command output: graph-send: HTTP 503 from Graph, deferring (message 351 bytes, request 468 bytes): {"error":{"code":"Mock"}} )
Dec 04 13:17:41 mailrelay postfix/pipe[845]: 5B63941FEC9: to=<user@example.org>, relay=graph, ..., dsn=4.3.0, status=deferred (temporary failure. Command output: graph-send: HTTP 429 from Graph, deferring (message 352 bytes, request 472 bytes): {"error":{"code":"Mock"}} )
Dec 04 13:17:48 mailrelay postfix/pipe[845]: EE3A741FECC: to=<user@example.org>, relay=graph, ..., dsn=4.3.0, status=deferred (temporary failure. Command output: graph-send: HTTP 504 from Graph, deferring - Graph may already have sent it, a retry can deliver it twice (message 358 bytes, request 480 bytes): {"error":{"code":"Mock"}} )
Dec 04 13:18:33 mailrelay postfix/pipe[845]: 0381541FEC7: to=<user@example.org>, relay=graph, ..., dsn=4.3.0, status=deferred (temporary failure. Command output: graph-send: no access token at /etc/tokens/token, deferring )
Dec 04 13:22:40 mailrelay postfix/smtp[624]: 7BBF241FF3D: to=<user@example.org>, relay=none, delay=0.07, delays=0.06/0.01/0/0, dsn=4.4.1, status=deferred (connect to mocksmtp[192.0.2.2]:2525: Connection refused)
Dec 04 13:29:05 mailrelay postfix/error[591]: 250BE41FF73: to=<user@example.org>, relay=none, delay=0.04, delays=0.02/0.01/0/0.02, dsn=4.3.2, status=deferred (deferred transport)
```

The last line comes from the smoke test's `defer_transports=smtp` and doesn't occur
in production. Each retry repeats the `qmgr ... (queue active)` line.

### Failed: refused at SMTP (no queue ID, or the message's own)

```
Dec 04 13:16:33 mailrelay postfix/smtpd[881]: NOQUEUE: reject: RCPT from localhost[127.0.0.1]: 554 5.7.1 <evil@example.net>: Sender address rejected: Access denied; from=<evil@example.net> to=<user@example.org> proto=ESMTP helo=<smoketest>
Dec 04 13:16:36 mailrelay postfix/smtpd[881]: NOQUEUE: reject: RCPT from printer.example.net[192.0.2.10]: 554 5.7.1 <user@example.org>: Recipient address rejected: Access denied; from=<printers@example.com> to=<user@example.org> proto=ESMTP helo=<smoketest>
Dec 04 13:24:04 mailrelay postfix/smtpd[524]: NOQUEUE: reject: MAIL from localhost[127.0.0.1]: 552 5.3.4 Message size exceeds fixed limit; from=<printers@example.com> proto=ESMTP helo=<smoketest>
Dec 04 13:16:41 mailrelay postfix/submission/smtpd[908]: warning: SASL authentication failure: Password verification failed
Dec 04 13:16:41 mailrelay postfix/submission/smtpd[908]: warning: printer.example.net[192.0.2.10]: SASL PLAIN authentication failed: authentication failure, sasl_username=printer-test@mailrelay.test.local
```

The first is the sender lockdown, the second is relay access denied (untrusted IP,
no login), and the third is `MESSAGE_SIZE_LIMIT` (announced size). A failed login
is not a mail record. It is an event.

### Failed: Graph 4xx (`status=bounced`, then a failure notice)

```
Dec 04 13:18:04 mailrelay postfix/pipe[845]: 37B5D41FEC7: to=<user@example.org>, relay=graph, delay=0.05, delays=0.01/0/0/0.04, dsn=5.3.0, status=bounced (service unavailable. Command output: graph-send: HTTP 400 from Graph, bouncing (message 354 bytes, request 472 bytes): {"error":{"code":"Mock"}} )
Dec 04 13:18:12 mailrelay postfix/pipe[1304]: AD10541FED4: to=<user@example.org>, relay=graph, ..., dsn=5.3.0, status=bounced (service unavailable. Command output: graph-send: MESSAGE TOO LARGE for Graph sendMail, HTTP 413, bouncing (message 360 bytes, request 480 bytes): {"error":{"code":"Mock"}} )
Dec 04 13:21:46 mailrelay postfix/pipe[574]: 2BA8241FEF8: to=<user@example.org>, relay=graph, ..., dsn=5.3.0, status=bounced (service unavailable. Command output: graph-send: erp@example.com via relay@example.com: HTTP 400 from Graph, bouncing (message 478 bytes, request 640 bytes): {"error":{"code":"Mock"}} )
```

`service unavailable.` is pipe(8)'s generic text for exit 69 (EX_UNAVAILABLE). The
reason a reader needs is the `Command output: graph-send: ...` part.

### Failed: bounce from the far side (smtp mode, connector)

```
Dec 04 13:32:12 mailrelay postfix/connector/smtp[552]: A877F42359D: to=<reject-me@example.org>, relay=mocksmtp[192.0.2.2]:25, delay=0.12, delays=0.01/0/0.09/0.01, dsn=5.1.1, status=bounced (host mocksmtp[192.0.2.2] said: 550 5.1.1 reject-me@example.org: recipient not found (in reply to RCPT TO command))
```

smtp mode gives the same line with tag `postfix/smtp`.

### Failed: given up after retrying (`status=expired`)

```
Dec 04 13:18:49 mailrelay postfix/qmgr[1776]: 7D6A241FECA: from=<printers@example.com>, status=expired, returned to sender
```

It comes from `qmgr` and has no `to=`, so it presumably covers every recipient still pending (tried with one recipient only).
It was forced here with `maximal_queue_lifetime=0`. In production it comes after 5
days (Postfix default).

### Held (blocked recipient `hold`)

```
Dec 04 13:17:01 mailrelay postfix/smtpd[881]: NOQUEUE: hold: RCPT from localhost[127.0.0.1]: <held@example.net>: Recipient address blocked by the relay (config/blocked_recipients); from=<printers@example.com> to=<held@example.net> proto=ESMTP helo=<smoketest>
Dec 04 13:17:01 mailrelay postfix/smtpd[881]: 0D22E41FEBF: client=localhost[127.0.0.1]
Dec 04 13:17:01 mailrelay postfix/cleanup[842]: 0D22E41FEBF: info: header Subject: held one from localhost[127.0.0.1]; from=<printers@example.com> to=<held@example.net> proto=ESMTP helo=<smoketest>
Dec 04 13:17:01 mailrelay postfix/cleanup[842]: 0D22E41FEBF: message-id=<20261204131701.0D22E41FEBF@mailrelay.test.local>
```

**No `qmgr` line follows**, and nothing says "held" under the queue ID. The
message just stops. When the held recipient is not the first, the hold line
carries the queue ID instead:

```
Dec 04 13:17:07 mailrelay postfix/smtpd[881]: 1674841FEC1: client=localhost[127.0.0.1]
Dec 04 13:17:07 mailrelay postfix/smtpd[881]: 1674841FEC1: hold: RCPT from localhost[127.0.0.1]: <held@example.net>: Recipient address blocked by the relay (config/blocked_recipients); from=<printers@example.com> to=<held@example.net> proto=ESMTP helo=<smoketest>
```

Release and delete:

```
Dec 04 13:17:26 mailrelay postfix/postsuper[1112]: 0D22E41FEBF: released from hold
Dec 04 13:17:26 mailrelay postfix/postsuper[1112]: Released from hold: 1 message
Dec 04 13:17:27 mailrelay postfix/qmgr[826]: 0D22E41FEBF: from=<printers@example.com>, size=361, nrcpt=1 (queue active)
Dec 04 13:17:27 mailrelay postfix/pipe[845]: 0D22E41FEBF: to=<held@example.net>, relay=graph, delay=26, ..., status=sent (delivered via graph service)
Dec 04 13:17:26 mailrelay postfix/postsuper[1106]: 1674841FEC1: removed
Dec 04 13:17:26 mailrelay postfix/postsuper[1106]: Deleted: 1 message
```

`postsuper -H ALL`, as in the smoke test, logs **only the count** (the README uses a queue ID, which also gives the per-message line above):
`postfix/postsuper[748]: Released from hold: 1 message`. The release then shows
only as the next `qmgr ... (queue active)` line for that queue ID.

### Blocked (blocked recipient `reject` / `discard`)

`reject` is per recipient. The message still goes to the others:

```
Dec 04 13:16:44 mailrelay postfix/smtpd[881]: CAC3041FEB8: client=localhost[127.0.0.1]
Dec 04 13:16:44 mailrelay postfix/smtpd[881]: CAC3041FEB8: reject: RCPT from localhost[127.0.0.1]: 550 5.7.1 <blocked@example.net>: Recipient address rejected: blocked by the relay (config/blocked_recipients); from=<printers@example.com> to=<blocked@example.net> proto=ESMTP helo=<smoketest>
...
Dec 04 13:16:44 mailrelay postfix/pipe[845]: CAC3041FEB8: to=<user@example.org>, relay=graph, ..., status=sent (delivered via graph service)
```

When the blocked recipient comes first, the reject line is `NOQUEUE: reject: RCPT
... <blocked@example.net>` (13:16:50), followed by `DB3E041FEBB: client=` for the
same message. When it is the only recipient, there is no queue ID at all.

`discard` drops the whole message. No subject line was logged for it:

```
Dec 04 13:17:13 mailrelay postfix/smtpd[881]: NOQUEUE: discard: RCPT from localhost[127.0.0.1]: <dropped@example.net>: Recipient address blocked by the relay (config/blocked_recipients); from=<printers@example.com> to=<dropped@example.net> proto=ESMTP helo=<smoketest>
Dec 04 13:17:13 mailrelay postfix/smtpd[881]: 299BE41FECD: client=localhost[127.0.0.1]
Dec 04 13:17:13 mailrelay postfix/cleanup[842]: 299BE41FECD: removed (discarded)
```

As the second recipient: `37EDA41FEC4: discard: RCPT ... <dropped@example.net>`,
then `37EDA41FEC4: removed (discarded)`. The accepted first recipient
`user@example.org` gets nothing either. `access(5)` says DISCARD "currently
affects all recipients of the message".

### Dropped

The glossary lists "dropped" apart from "blocked", but no line is a deliberate
drop other than `discard`. These lines remove a message without delivery, and they
are the candidates (to be settled in #14/#15):

```
Dec 04 13:17:26 mailrelay postfix/postsuper[1106]: 1674841FEC1: removed          (deleted by hand, postsuper -d)
Dec 04 13:18:49 mailrelay postfix/qmgr[1776]: 9346741FEC9: from=<>, status=expired, returned to sender   (a notice that expired: no further notice was logged)
Dec 04 13:20:48 mailrelay postfix/pipe[555]: 1587541FEE5: to=<printers@example.com>, ..., status=bounced (service unavailable. Command output: graph-send: FAILURE NOTICE NOT SENT to printers@example.com (no mailbox to send it from): original message 08AC241FEE7, failed recipients user@example.org )
```

The last one doesn't drop the original. That message has already failed. What
disappears is the notice about it.

### Failure notices (a new message with a new queue ID)

The `bounce` line links the two queue IDs. The notice has `from=<>`.

```
Dec 04 13:18:04 mailrelay postfix/pipe[845]: 37B5D41FEC7: to=<user@example.org>, ..., status=bounced (... HTTP 400 from Graph, bouncing ...)
Dec 04 13:18:04 mailrelay postfix/cleanup[842]: 4340D41FEC2: message-id=<20261204131804.4340D41FEC2@mailrelay.test.local>
Dec 04 13:18:04 mailrelay postfix/bounce[1406]: 37B5D41FEC7: sender non-delivery notification: 4340D41FEC2
Dec 04 13:18:04 mailrelay postfix/qmgr[826]: 4340D41FEC2: from=<>, size=2493, nrcpt=1 (queue active)
Dec 04 13:18:04 mailrelay postfix/qmgr[826]: 37B5D41FEC7: removed
Dec 04 13:18:04 mailrelay postfix/pipe[1298]: 4340D41FEC2: to=<printers@example.com>, relay=graph, delay=0.06, ..., dsn=2.0.0, status=sent (delivered via graph service)
```

That last line is misleading. `graph-send.sh` actually posted the notice as
`noreply@example.com` to `notices@example.com` (`FAILURE_NOTICE_*`), and Postfix
logs the bounce's envelope recipient. When the notice can't be sent,
`graph-send.sh` names the original queue ID itself:

```
... 54B9941FEC3: to=<printers@example.com>, ..., status=bounced (service unavailable. Command output: graph-send: FAILURE NOTICE NOT SENT to notices@example.com (original message 3E4A441FEC9, failed recipients user@example.org): HTTP 403 from Graph, bouncing (message 721 bytes, request 964 bytes): {"error":{"code":"Mock"}} )
... 9346741FEC9: to=<printers@example.com>, ..., status=deferred (temporary failure. Command output: graph-send: FAILURE NOTICE NOT SENT to notices@example.com (original message 7D6A241FECA, failed recipients user@example.org): HTTP 503 from Graph, deferring ...)
```

The expired original also gets a notice: `7D6A241FECA: sender non-delivery
notification: 9346741FEC9`. Postmaster notices (`double-bounce@`) weren't produced.
Reading `graph-send.sh`, they would log the same `FAILURE NOTICE NOT SENT ... (no mailbox to
send it from)`.

### Client sender mapping and `rewrite` route (a new queue ID after re-injection)

```
Dec 04 13:21:26 mailrelay postfix/smtpd[565]: NOQUEUE: filter: RCPT from localhost[127.0.0.1]: <erp@supplier.example>: Sender address triggers FILTER address-rewrite:erp@example.com; from=<erp@supplier.example> to=<user@example.org> proto=ESMTP helo=<smoketest>
Dec 04 13:21:26 mailrelay postfix/smtpd[565]: DE96441FEF8: client=localhost[127.0.0.1]
Dec 04 13:21:26 mailrelay postfix/cleanup[571]: DE96441FEF8: info: header Subject: rewritten route from localhost[127.0.0.1]; from=<erp@supplier.example> to=<user@example.org> proto=ESMTP helo=<smoketest>
Dec 04 13:21:26 mailrelay postfix/cleanup[571]: DE96441FEF8: message-id=<20261204132126.DE96441FEF8@mailrelay.test.local>
Dec 04 13:21:26 mailrelay postfix/qmgr[549]: DE96441FEF8: from=<erp@supplier.example>, size=368, nrcpt=1 (queue active)
Dec 04 13:21:26 mailrelay postfix/pickup[548]: F121241FEF7: uid=65534 from=<erp@example.com>
Dec 04 13:21:26 mailrelay postfix/cleanup[571]: F121241FEF7: info: header Subject: rewritten route from local; from=<erp@example.com> to=<user@example.org>
Dec 04 13:21:26 mailrelay postfix/cleanup[571]: F121241FEF7: message-id=<20261204132126.DE96441FEF8@mailrelay.test.local>
Dec 04 13:21:26 mailrelay postfix/pipe[614]: DE96441FEF8: to=<user@example.org>, relay=address-rewrite, ..., dsn=2.0.0, status=sent (delivered via address-rewrite service)
Dec 04 13:21:26 mailrelay postfix/qmgr[549]: DE96441FEF8: removed
Dec 04 13:21:26 mailrelay postfix/qmgr[549]: F121241FEF7: from=<erp@example.com>, size=483, nrcpt=1 (queue active)
Dec 04 13:21:27 mailrelay postfix/pipe[574]: F121241FEF7: to=<user@example.org>, relay=graph, ..., dsn=2.0.0, status=sent (delivered via graph service)
```

A client mapping looks the same, with
`SASL login name triggers FILTER sender-rewrite:lobby@example.com` or
`Client host triggers FILTER sender-rewrite:ip@example.com` and
`relay=sender-rewrite`. `uid=65534` is presumably `nobody`, the pipe user in `master.cf`.
The first leg's `status=sent` means only "handed back to Postfix", not "sent to
Microsoft 365".

**The message-id is the only thing in the log that links the two legs.** It is
there only when the message had a `Message-ID` header. From a client that isn't
local, Postfix doesn't add one (`local_header_rewrite_clients` defaults to
`permit_inet_interfaces`, and `always_add_missing_headers = no`, postconf(5)), and
`sender-rewrite.sh` re-injects with `sendmail -G`, which adds none either. A
mapped account on 587 that sends no Message-ID:

```
Dec 04 13:21:37 mailrelay postfix/cleanup[571]: F421841FF0B: message-id=<>
Dec 04 13:21:37 mailrelay postfix/cleanup[571]: 1355B41FF1E: message-id=<>
```

## 3. Joining lines into one mail record

1. **Queue ID** is the key within one queue file. Every line that carries a queue
   ID joins by it. These are `smtpd client=`, `smtpd reject|hold|discard|filter`
   once the transaction has one, `cleanup` (subject, message-id,
   `removed (discarded|canceled)`), `qmgr` (from, size, nrcpt, `expired`,
   `removed`), every delivery line (`to=`), `bounce`, and `postsuper` per message.
   The record is complete at `qmgr ... removed`, `cleanup ... removed (...)` or
   `postsuper ... removed`. A held message stays open.
   - Queue IDs are short and repeat. They are derived from the inode and the time
     (`enable_long_queue_ids` in postconf(5)), so the key must be (queue ID, first
     seen time), and a record must be closed at its `removed` line.
   - Fields per line: `client=` gives the client and account, `qmgr from=` the
     envelope sender and `size=` (bytes), `nrcpt=` the recipient count, and each
     `to=` one recipient with its outcome. The `to=` in a subject line is only the
     **most recent** recipient (`state->recip` in `cleanup_act_log`,
     `src/cleanup/cleanup_message.c`). The `1C1C741FEB2` line shows only
     `hidden@example.org` of two.
2. **Failure notice → original:**
   `<orig>: sender non-delivery notification: <notice>` (the `bounce` line). A
   notice is a child of the original's record, not a record of its own. Its
   failure names the original as well (`original message <qid>`).
3. **Re-injection chain (mapping, rewrite route):** the first leg ends in
   `relay=sender-rewrite|address-rewrite status=sent`. The second leg starts with
   `pickup ... uid=65534 from=<mailbox>` within the same second, and has the
   **same message-id**. Join on message-id, limited to `uid=65534` pickups within a
   few seconds after the first leg. The record's outcome is the second leg's. The
   record keeps the first leg's client, the original sender ("as mailbox X") and
   the subject. Without a message-id the join is only by time and sender. Under
   load it can pick the wrong leg, which is why `always_add_missing_headers = yes`
   is proposed below.
4. **NOQUEUE lines** (next section).

Message-ids alone can't be the key. A printer may repeat one, and a message without
one logs `message-id=<>`.

## 4. Subject logging

**The rule.** `header_checks = regexp:/etc/postfix/subject_checks`, holding:

```
/^Subject:/ INFO
```

`INFO` logs an `info:` record and goes on to the next header. `WARN` logs
`warning:` instead (header_checks(5), Postfix 2.8+). Header checks see "one
logical header at a time, even when a message header spans multiple lines". With
`INFO` the subject lines read as routine, while `WARN` would make every message
look like a warning in the raw log. Use `INFO`. Optional text after `INFO` is
appended after `helo=<...>: `, which the parser can use as a marker, e.g.
`INFO dashboard`.

**The line** (`cleanup_act_log`, `src/cleanup/cleanup_message.c`:
`"%s: %s: %s %.200s from %s;"` plus `from=`, `to=`, `proto=`, `helo=`):

```
Dec 04 13:15:40 mailrelay postfix/cleanup[559]: 3232441BA03: info: header Subject: Monthly report from localhost[127.0.0.1]; from=<printers@example.com> to=<user@example.org> proto=ESMTP helo=<smoketest>
Dec 04 13:16:17 mailrelay postfix/cleanup[784]: C38AC41FEB2: warning: header Subject: warn variant from localhost[127.0.0.1]; from=<printers@example.com> to=<user@example.org> proto=ESMTP helo=<smoketest>
```

**Parsing.** The subject runs from `header Subject: ` to the **last**
` from <client>; from=<` on the line, where `<client>` is `host[ip]`, `local` or
`unknown`. A subject can contain " from ". The `%.200s` cuts the whole header
(`Subject: ` included) at 200 characters with no marker. An 800-character subject
was logged as `Subject: ` plus 191 characters. The dashboard must say a long
subject may be cut.

**Encoded and 8-bit subjects.** Header checks see the encoded form (header_checks(5),
"when message headers are encoded (RFC 2047) then the rules need to be specified
for the encoded form"), and the log shows it:

```
E107641FEC1: info: header Subject: =?utf-8?Q?Pr=C3=BCfung_f=C3=A4llt_aus?= from localhost[127.0.0.1]; ...
61036420734: info: header Subject: =?UTF-8?B?U2NhbiB2b20gRHJ1Y2tlciDDvGJlciBkYXMgTGFnZXI=?=? =?UTF-8?B?IGZsdXIgMw==?= from localhost[127.0.0.1]; ...
A8BBD42074A: info: header Subject: Prüfung ohne Kodierung from localhost[127.0.0.1]; ...
```

- The dashboard decodes encoded words itself. `failure-notice.sh decode_subject`
  already does this, and the smoke test shows it turning the Q example into
  "Prüfung fällt aus".
- A **folded** header keeps its line break. In this capture it was logged as `?` (seen, not documented). Above, `?=? =?UTF-8?B?`
  is `?=`, newline, space, `=?`. The decoder must treat `?` followed by whitespace
  between two encoded words as folding whitespace. The raw form `?=?` can't be told
  apart from a literal `?` in the subject in every case, so this is a best effort.
- Raw 8-bit UTF-8 arrives unchanged. Other 8-bit charsets (e.g. Latin-1 from an old
  printer) would arrive as bytes that aren't valid UTF-8, so the reader must decode
  with replacement. That case is **unverified**.
- A cut-off line can end inside an encoded word. Show what decodes, then an
  ellipsis.

**Where the subject is logged.** Once per queue file. A re-injected message logs
it twice (both legs, `from local` on the second). A `discard`ed message never logs
it.

## 5. The NOQUEUE problem and a proposal

With `smtpd_delay_open_until_valid_rcpt = yes` (the default), Postfix "postpone[s]
the start of an SMTP mail transaction until a valid RCPT TO command is received...
rejected recipients are logged with NOQUEUE instead of a mail transaction ID"
(postconf(5)). The smoke logs show three cases:

| Case | Lines |
|---|---|
| All recipients refused | `NOQUEUE: reject` only. The record has no queue ID. |
| A refused or held recipient **before** the first accepted one | `NOQUEUE: reject/hold/discard/filter`, then `<qid>: client=` from the **same** `smtpd[pid]` |
| After the first accepted one | `<qid>: reject/hold/discard/filter` |

**Linking without a config change.** One smtpd process serves one SMTP session at a
time, so a line's `postfix/[submission/]smtpd[pid]` tag and the order of lines are
enough. For each pid, keep the `NOQUEUE` lines since the last `connect from`,
`<qid>: client=` or `disconnect`. When `<qid>: client=` comes with the same client
and its later lines show the same `from=`, attach them to that queue ID. On
`disconnect`, or on a new `MAIL` (a new `from=`), whatever is left becomes its own
"refused" record. This relies on the lines of one pid arriving in order. They did
in every capture, but no document promises it (**unverified**). A single SMTP
session with several transactions makes it fiddly.

**Proposed: `smtpd_delay_open_until_valid_rcpt = no`** when the dashboard is
enabled. Verified in extras-verify:

```
Dec 04 13:32:37 mailrelay postfix/smtpd[566]: 89583423563: client=localhost[127.0.0.1]
Dec 04 13:32:37 mailrelay postfix/smtpd[566]: 89583423563: reject: RCPT from localhost[127.0.0.1]: 554 5.7.1 <evil@example.net>: Sender address rejected: Access denied; from=<evil@example.net> to=<user@example.org> proto=ESMTP helo=<smoketest>
Dec 04 13:32:37 mailrelay postfix/cleanup[571]: 89583423563: removed (canceled)
Dec 04 13:32:41 mailrelay postfix/submission/smtpd[588]: 8DD16423575: filter: RCPT from printer.example.net[192.0.2.10]: <printer-lobby@mailrelay.test.local>: SASL login name triggers FILTER sender-rewrite:lobby@example.com; ...
```

The reject and filter lines then carried the queue ID. Hold and discard were not rerun with this setting, but go through the same smtpd step (**unverified**). A fully
refused transaction closes with `removed (canceled)`. The join becomes queue ID
only. The cost is the work the default avoids (postconf(5): it "reduces the use of disk, CPU and memory resources"), a queue file opened per transaction, which is
negligible at printer volume. It doesn't change what is accepted or refused. A
refusal at `MAIL FROM` (e.g. `552` size, `NOQUEUE: reject: MAIL from`) should stay
`NOQUEUE`, because no transaction exists yet (**unverified**, not run with this
setting). That line stands alone anyway, as does a refused login.

**Also proposed: `always_add_missing_headers = yes`**, so that every message gets a
`Message-ID` (`<date>.<qid>@<myhostname>`). Verified: the mapped account on 587,
whose message had none, then logged
`8DD16423575: message-id=<20261204133241.8DD16423575@mailrelay.test.local>`, and
the re-injected leg `A081A423588` logged the same message-id. That makes join 3
exact. It also adds a `Date:` and a `From:` where they are missing. That changes
messages (slightly), so it needs a decision. A narrower alternative is for
`sender-rewrite.sh` to add a `Message-ID` only when there is none.

## 6. Events for a non-technical reader

The sentences are proposals. `<...>` marks values taken from the line.

| Raw line (pattern) | Plain-language sentence | Level |
|---|---|---|
| `postfix/master[1]: daemon started -- version 3.10.13, configuration /etc/postfix` | The relay started. | info |
| `postfix/master[1]: reload -- version ...` | The relay reloaded its settings. | info |
| `Outbound mode: graph` | Mail goes to Microsoft 365 through Graph. | info |
| `Loaded 3 blocked recipient(s): 1 reject, 1 hold, 1 discard.` (also `Loaded N trusted network(s)`, `SASL client account(s)`, `client sender mapping(s)`, `sender route(s)`, `Connector: 2 sender(s) go by SMTP to [mocksmtp]:25.`) | The relay loaded its lists: 3 blocked addresses, ... | info |
| `Initial access token obtained (valid 3600s).` | Signed in to Microsoft 365. | info |
| `token-refresher: new access token, valid for 3600s` | Sign-in to Microsoft 365 renewed, valid for 1 hour. | info |
| `fetch-token: ERROR: HTTP 401: {"error":"invalid_client","error_description":"AADSTS7000215: Invalid client secret provided."}` | Sign-in to Microsoft 365 failed: the client secret is wrong. Mail waits until it works. The relay tries again every minute. | error |
| `WARNING: initial token fetch failed - check TENANT_ID/CLIENT_ID/CLIENT_SECRET.` | At startup the relay couldn't sign in to Microsoft 365. Check the app registration settings. | error |
| `graph-send: no access token at /etc/tokens/token, deferring` (in a deferred line) | A message waits because the relay isn't signed in. | warning |
| `TLS certificate: self-signed, expires Dec  1 13:24:18 2036 GMT.` | The relay uses its own certificate (expires 1 Dec 2036). | info |
| `TLS certificate: self-signed, until the Let's Encrypt sidecar has obtained one.` | The relay is waiting for its Let's Encrypt certificate. | info |
| `TLS certificate: Let's Encrypt, expires Dec 10 13:30:49 2026 GMT.` / `TLS certificate: config/tls, expires ...` | The relay uses the certificate from Let's Encrypt / from config/tls, valid until <date>. | info |
| `TLS certificate: installed a new one from Let's Encrypt, expires Mar  4 13:31:21 2027 GMT.` | The relay switched to a new certificate, valid until 4 Mar 2027. | info |
| `WARNING: the TLS certificate from Let's Encrypt expires Dec 10 13:30:49 2026 GMT, in less than 14 days.` | The certificate expires in less than 14 days (10 Dec 2026). | warning |
| `WARNING: the certificate from config/tls and its key don't belong together; keeping the current one.` | A new certificate in config/tls doesn't match its key. The relay keeps the old one. | warning |
| `FATAL: /config/trusted_networks: invalid entry '192.168.10.21/24': ...` (any `FATAL:`) | The relay didn't start: `<text after FATAL:>`. | error |
| `FATAL: MESSAGE_SIZE_LIMIT '30' is 30 bytes, outside 1M to 150M.` | The relay didn't start: the message size limit is invalid. | error |
| `warning: <client>: SASL PLAIN authentication failed: ..., sasl_username=printer-test@...` | Printer account "printer-test" failed to log in (wrong password). | warning |
| `NOQUEUE: reject: RCPT from <client>: 554 5.7.1 <user@...>: Recipient address rejected: Access denied` | A device at <ip> tried to send without being allowed (not in a trusted network, no login). | warning |
| `<qid>: released from hold` / `Released from hold: N message` | N held messages were released and will be sent. | info |
| `<qid>: removed` from `postsuper` / `Deleted: N message` | N held or queued messages were deleted by hand. | info |
| `graph-send: ... HTTP 504 from Graph, deferring - Graph may already have sent it` | Microsoft 365 didn't answer in time. The message will be tried again and may arrive twice. | warning |
| `graph-send: FAILURE NOTICE NOT SENT to <x> (no mailbox to send it from): original message <qid>, failed recipients <r>` | A message to <r> failed, and nobody was told, because no notice mailbox is set up. | warning |
| `connect to mocksmtp[...]:2525: Connection refused` (no queue ID) | The relay can't reach the Microsoft 365 / connector server. Mail waits. | warning |

Reasons for mail records, from the `status=` text:

| Raw text | Plain-language reason |
|---|---|
| `status=sent (delivered via graph service)` | Sent through Microsoft 365. |
| `status=sent (250 ...)` from `connector/smtp` | Sent through the connector. |
| `HTTP 503`/`5xx`/`000 from Graph, deferring` | Microsoft 365 is unavailable. The relay will try again. |
| `HTTP 429 from Graph, deferring` | Microsoft 365 asked the relay to slow down. It will try again. |
| `HTTP 403 from Graph, bouncing` | Microsoft 365 refused: the relay may not send as this sender. |
| `HTTP 400 from Graph, bouncing` | Microsoft 365 refused the message as invalid. |
| `MESSAGE TOO LARGE for Graph sendMail, HTTP 413` | Too large for Microsoft 365. |
| `said: 550 5.1.1 ... recipient not found (in reply to RCPT TO command)` | The receiving server says this recipient doesn't exist. |
| `status=expired, returned to sender` | Gave up after retrying for 5 days. |
| `Sender address rejected: Access denied` | Refused: this sender address isn't allowed. |
| `Recipient address rejected: blocked by the relay` | Blocked: this recipient is on the blocked list. |
| `hold: ... Recipient address blocked by the relay` | Held: this recipient is on the hold list. It waits for IT. |
| `discard: ... Recipient address blocked by the relay` | Dropped without sending: a recipient is on the discard list. |
| `552 5.3.4 Message size exceeds fixed limit` | Refused: larger than the relay's size limit. |

Lines worth **hiding** from the events view: TLS handshakes, `connect`/`disconnect`,
`lost connection after CONNECT from localhost` (port probes, such as the smoke
test's `nc -z` wait), `anvil` statistics, `updating /etc/...` at boot,
`postfix/postlog: starting the Postfix mail system`, and the busybox
`syslogd started` line.

## 7. Gaps: where the relay would need to log more

1. **Script lines have no timestamp** (section 1). The log file contract must add
   one, or the scripts must print one.
2. **A successful `via` route doesn't log the mailbox.** pipe(8) does log "a
   limited amount of command output" after a successful delivery (Postfix 3.0+). So
   `graph-send.sh` could print `sent as relay@example.com` on success, and it would
   appear in the `status=sent (...)` line. Not tested. `graph-send.sh`'s comment
   says output is logged only on failure, which pipe(8) contradicts for 3.0+.
3. **A failure notice that was sent is logged with the wrong recipient**
   (`to=<printers@example.com>` while it went to `notices@example.com`). The same
   success-output fix applies.
4. **The re-injection chain has no explicit link** when the message had no
   Message-ID. `always_add_missing_headers = yes`, or a Message-ID added by
   `sender-rewrite.sh`, fixes it. Alternatively, `sender-rewrite.sh` could print
   `${queue_id}` (pipe(8) macro, Postfix 2.11+) on success. That gives only the
   first leg's ID, because `sendmail` doesn't print the new one.
5. **Hold has no line under the queue ID** when the held recipient came first, and
   `postsuper -H ALL` logs only a count (`-d ALL` probably does too, **unverified**). Held messages and their
   recipients should come from the status file (`postqueue -j`, map #10), not
   from the log.
6. **Recipients are incomplete until delivery.** The subject line shows one `to=`,
   `qmgr` only `nrcpt=`. For a held or discarded message, the log names only the
   recipient that triggered the rule. A discarded message's other recipients are
   never logged.
7. **NOQUEUE** needs per-pid state unless `smtpd_delay_open_until_valid_rcpt = no`
   (section 5).
8. **Subjects** are cut at 200 characters with no marker, and keep folding as `?`
   (section 4).
9. **smtp mode** is not covered for real Microsoft 365 replies, for sasl-xoauth2
   token failures (through busybox `syslogd`, format above), or for M365 refusing
   the envelope sender. A run against a test tenant would capture them.
10. **Token renewal failures from the refresher** are logged only by `fetch-token`
    (`fetch-token: ERROR: ...`). The refresher logs nothing of its own on failure,
    so "retrying in 60 s" can't be read from the log. At boot the same error is
    logged twice in a row, from the entrypoint and from the refresher's first try.

## Sources

- Captured logs: smoke stacks run 2026-12-04, sections listed above. Postfix
  3.10.13.
- Relay source: `postfix/main.cf.tmpl`, `postfix/master.cf`,
  `scripts/graph-send.sh`, `scripts/sender-rewrite.sh`,
  `scripts/failure-notice.sh`, `scripts/token-refresher.sh`,
  `scripts/fetch-token.sh`, `scripts/tls-cert.sh`, `scripts/entrypoint.sh`,
  `scripts/config-tables.sh`, `scripts/outbound-graph.sh`,
  `scripts/outbound-smtp.sh`.
- Postfix manual pages, from the Postfix source mirror
  (https://github.com/vdukhovni/postfix, `postfix/man/`; postfix.org returned 402
  to the fetcher): header_checks(5) (INFO, WARN, HOLD, logical headers, RFC 2047),
  access(5) (HOLD, DISCARD), postconf(5) (`smtpd_delay_open_until_valid_rcpt`,
  `enable_long_queue_ids`, `local_header_rewrite_clients`,
  `always_add_missing_headers`, `header_size_limit`, `maillog_file`), pipe(8)
  (`${queue_id}`, command output after success), postsuper(1).
- Postfix source: `postfix/src/cleanup/cleanup_message.c`, `cleanup_act_log()`
  (subject line format, `%.200s`, `to=` is the latest recipient).
