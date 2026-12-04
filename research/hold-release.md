# Releasing held mail: `postsuper -H` versus `postsuper -r`

Research for README step 3d (`config/blocked_recipients`, action `hold`).
Researched 2026-12-04 against the relay at `f70931c` (Postfix 3.10.13, Debian trixie).

**Sources.** Postfix source at tag `v3.10.13` (commit `fe8011b2225e66ccb8cafe66c686cbf809396b21`)
of the mirror <https://github.com/vdukhovni/postfix>. Paths below are relative to
`postfix/` in that tree, and line numbers are from that tag. For version history,
`HISTORY` in the same tree and the files at tags `v3.0.0` and `v3.4.0`. Repo files
are cited at `f70931c`.

**Experiment.** This note explains an earlier run of the graph test stack with
`test/fixtures-mapped` and a held recipient. In that run, after `-H` the message went
through `sender-rewrite`, and after `-r` it went to the default transport with the
original sender. The experiment was **not** re-run for this note because another
smoke stack (`postfix-oauth-test-*`) was running. Everything below comes from
reading the source, and each claim has its citation.

## How the repo uses FILTER and HOLD

- Mapped senders get a `FILTER` from three access maps. `scripts/config-tables.sh`
  writes `<client-cidr> FILTER sender-rewrite:<mailbox>` (`check_client_access`),
  `<account>@<host> FILTER sender-rewrite:<mailbox>` (`check_sasl_access`), and
  `<address> FILTER address-rewrite:<mailbox>` (`check_sender_access`). All three
  sit in `smtpd_sender_restrictions` (`write_sender_policy`).
- `sender-rewrite` and `address-rewrite` are `pipe(8)` transports
  (`postfix/master.cf`). Each runs `scripts/sender-rewrite.sh`, which rewrites
  `From:` and **re-injects** the message with `sendmail -G -i -f <mailbox>`
  (`scripts/sender-rewrite.sh`, the `"$SENDMAIL" -G -i -f "$mailbox"` line). The
  copy that goes to Graph or the connector is therefore a new local submission
  with its own queue file.
- `main.cf` sets no `content_filter`. `postfix/` and `scripts/` contain no
  `content_filter` setting (checked with grep).
- `blocked_recipients` entries with `hold` become a recipient access map with
  `HOLD` (`scripts/config-tables.sh`, `load_blocked_recipients`).

## 1. Why `-r` loses the FILTER and `-H` keeps it

### How smtpd records FILTER and HOLD

- In `src/smtpd/smtpd_check.c` 2483-2527, an access-map `FILTER transport:dest`
  does `UPDATE_STRING(state->saved_filter, cmd_text)`, so a later FILTER overwrites
  an earlier one. `HOLD` does `state->saved_flags |= CLEANUP_FLAG_HOLD`. Both return
  `DUNNO`, so restriction evaluation continues. The same function handles client,
  SASL, sender and recipient access maps, so all of them write the **same**
  `saved_filter` and `saved_flags`.
- At end of data, smtpd sends these to cleanup in the **extracted** segment
  (`src/smtpd/smtpd.c` 3781-3802):
  `rec_fputs(..., REC_TYPE_XTRA, "")`, then `REC_TYPE_FILT` with `saved_filter`,
  `REC_TYPE_RDR` with `saved_redirect`, BCC `REC_TYPE_RCPT` records, and
  `REC_TYPE_FLGS` with `saved_flags`.
- Record types are in `src/global/rec_type.h`: `REC_TYPE_FILT 'L'` (42, "loop
  filter transport"), `REC_TYPE_RDR '>'` (52), `REC_TYPE_FLGS 'f'` (53, "cleanup
  processing flags"), and `REC_TYPE_CTIME 'c'` (39, "create time").

### What cleanup writes to the queue file

- **FILTER is stored in the file.** In the extracted segment, cleanup passes
  non-recipient records through unchanged (`src/cleanup/cleanup_extracted.c`
  295-302: `cleanup_out(state, type, buf, len)`). The `L` record ends up in the
  queue file.
- **HOLD is not stored in the file.** `REC_TYPE_FLGS` is consumed:
  `/* Not part of queue file format. */ ... state->flags |= extra_opts; return;`
  (`src/cleanup/cleanup_extracted.c` 122-131; the same code for the envelope is in
  `src/cleanup/cleanup_envelope.c` 140-149). `CLEANUP_FLAG_HOLD` only makes cleanup
  finish the file in the `hold` directory instead of `incoming`
  (`src/cleanup/cleanup_api.c` 296-316: `state->queue_name = mystrdup(MAIL_QUEUE_HOLD)`).
  The only record of "held" is **where the file sits**.
- **The expiry clock is stored in the file.** For the `T` (arrival time) record,
  cleanup keeps the first one it sees and writes its **own**
  `create_time=<now>` attribute. Any incoming `create_time` is dropped:
  `if (mapped_type == REC_TYPE_CTIME) /* Use our own expiration time base record instead. */ return;`
  (`src/cleanup/cleanup_envelope.c` 369-381). `create_time` maps to
  `REC_TYPE_CTIME` in `src/global/rec_attr_map.c` 49-50.

### `postsuper -H`: a rename, nothing else

`release_one()` (`src/postsuper/postsuper.c` 737-770) renames the file from `hold`
to `deferred`: `mail_queue_path(new_path_buf, MAIL_QUEUE_DEFERRED, queue_id); postrename(...)`.
The mass form `-H ALL` does the same (1193-1200). The content is not touched, so the
`L` record and the `create_time` stay as they were. When qmgr reads the file, the
last `L` record wins (`src/qmgr/qmgr_message.c` 644-648). For each recipient,
"Content filtering overrides the address resolver" (1114-1138): transport :=
`filter_xport`, nexthop := the part after `:`. So the released message goes to
`sender-rewrite:<mailbox>` or `address-rewrite:<mailbox>`, as the experiment showed.

### `postsuper -r`: back through pickup and cleanup

- `requeue_one()` (`src/postsuper/postsuper.c` 636-682) renames the queue file into
  `maildrop` and sets its atime and mtime to now (`utime(...)`, 670-673). `-r ALL`
  renames only (1139-1147).
- `pickup(8)` copies maildrop files record by record to a **new** cleanup
  transaction (`src/pickup/pickup.c` `copy_segment()` 228-317). In the envelope and
  extracted segments it drops the FILTER and REDIRECT records:

  ```c
  /* As documented in postsuper(1), ignore content filter record. */
  if (*expected != REC_TYPE_CONTENT[0]) {
      if (type == REC_TYPE_FILT)
          /* Discard FILTER record after "postsuper -r". */
          continue;
      if (type == REC_TYPE_RDR)
          /* Discard REDIRECT record after "postsuper -r". */
          continue;
  }
  ```
  (`src/pickup/pickup.c` 268-281). In the extracted segment it also drops the
  return-receipt (`r`) and errors-to (`e`) records, plus `A` attributes that
  `rec_attr_map()` does not know ("Discard other/header/body action after
  'postsuper -r'", 282-296).
- **Trusted and untrusted maildrop files are treated alike here.** The FILTER and
  REDIRECT drop does not depend on the file's owner. A file owned by
  `$mail_owner` and not world-readable counts as requeued
  (`MAIL_IS_REQUEUED`, 369-370). That status changes only two things: the log
  line includes `orig_id=` (372-380), and Milters are switched off for it
  (`cleanup_flags &= ~CLEANUP_FLAG_MILTER`, 484-486). Named attributes in *user*
  submissions are filtered earlier by `postdrop(1)` ("Records with named attributes
  are filtered by postdrop(1)", 245).
- Pickup then adds the **local-submission** content filter, the same as for new
  `sendmail` mail: `if (*var_filter_xport) rec_fprintf(cleanup, REC_TYPE_FILT, "%s", var_filter_xport);`
  ("Add content inspection transport. See also postsuper(1).", 343-350). This repo
  sets no `content_filter`, so the requeued file has **no `L` record**. qmgr then
  resolves the recipient normally, to `default_transport` (graph) or a
  sender-dependent transport, with the original envelope sender. This matches the
  experiment.
- `postsuper(1)` documents this (`src/postsuper/postsuper.c` 178-200). A requeued
  message is "copied by the pickup(8) and cleanup(8) daemons to a new queue file.
  In many respects its handling differs from that of a new local submission." It
  is "not subjected to the smtpd_milters or non_smtpd_milters settings". It is
  "subjected again to mail address rewriting and substitution ... The address
  rewriting context (local or remote) is the same as when the message was
  received". It "is subjected to the same content_filter settings (if any) as used
  for new local mail submissions."
- This is deliberate and old. `HISTORY` at 20020918 (line 6984) says: "Bugfix: pickup
  should not preserve INSPECT or FILTER records from 'postsuper -r'."

### Is HOLD kept on `-r`?

**No.** HOLD was never written into the file (see above), so there is nothing to
carry over. Moving the file out of `hold` into `maildrop` ends the hold. The
recipient access map that set HOLD is an smtpd restriction, and pickup to cleanup
does not run smtpd restrictions. The requeued message is not held again and goes
out. The one exception, from code reading only: cleanup still applies
`header_checks` and `body_checks` to the requeued message, because pickup passes
`CLEANUP_FLAG_MASK_EXTERNAL`, which includes `CLEANUP_FLAG_FILTER`
(`src/pickup/pickup.c` 481-483; `src/global/cleanup_user.h` 19, 29-35). A
`HOLD` or `FILTER` from a header or body check would therefore fire again. This
repo uses no `HOLD` or `FILTER` in header checks. **Unconfirmed by experiment.**

### What else from the smtpd decision `-r` loses

- **FILTER from any access map.** Client (`check_client_access cidr:...client_sender_filter.cidr`),
  SASL (`check_sasl_access ...client_sender_filter_accounts`) and sender
  (`sender_route_filter`) all end up in the same single `L` record, which pickup
  drops. In this repo that covers per-IP and per-account mailbox mapping
  (`config/client_senders`) and per-address `rewrite` (`config/sender_routes`).
- **REDIRECT** (`>` record): dropped as well (pickup.c 278-280). Not used here.
- **HOLD and DISCARD** flags: never stored (see above).
- **Milter results**: Milters are not run again (pickup.c 484-486). Not used here.
- **Kept**: the envelope sender, recipients (including smtpd BCC recipients, which
  are ordinary `R` records), the `T` arrival time (first `T` wins,
  cleanup_envelope.c 372-377), and envelope `A` attributes such as the rewrite
  context. pickup drops `A` attributes only in the extracted segment. Routing
  that qmgr derives from the sender at delivery time should also survive:
  `sender_dependent_default_transport_maps` for connector senders, and the
  `graph-send.sh` lookup of `sender_routes` `via` mailboxes. That is inferred from
  where those lookups happen. **Unconfirmed by experiment.**
- **Content filter**: replaced by `content_filter` as for local submissions. Here
  that means none.

## 2. Expiry after `postsuper -H`

**Yes. A released message older than `maximal_queue_lifetime` gets one delivery
attempt. It is returned to the sender only if that attempt leaves a recipient
deferred (a temporary failure).** A successful delivery is just delivered. A
permanent failure bounces as usual.

- `postconf(5)` (`proto/postconf.proto` 2989-2994), for `maximal_queue_lifetime`:
  "Consider a message as undeliverable, when delivery fails with a temporary
  error, and the time in the queue has reached the maximal_queue_lifetime
  limit." `bounce_queue_lifetime` (764-771) says the same for bounce messages
  (null sender). Both default to `5d`. qmgr clamps `bounce_queue_lifetime` to at
  most `maximal_queue_lifetime` (`src/qmgr/qmgr.c` 720-723).
- `postsuper(1)` `-h` (`src/postsuper/postsuper.c` 137-140): "while mail is 'on
  hold' it will not expire when its time in the queue exceeds the
  maximal_queue_lifetime or bounce_queue_lifetime setting. It becomes subject to
  expiration after it is released from 'hold'." `-H` (153-155): "specify
  'postsuper -r' to release mail that was kept on hold for a significant fraction
  of $maximal_queue_lifetime or $bounce_queue_lifetime, or longer." `access(5)`
  `HOLD` (`proto/access` 313-316) adds: "Use 'postsuper -H' only for mail that will
  not expire within a few delivery attempts."
- **Where qmgr decides.** `qmgr_active_done_25_generic()` (`src/qmgr/qmgr_active.c`
  441-470), after the comment "If we get to this point we have tried all
  recipients for this message. If the message is too old, try to bounce it." (447):

  ```c
  if (message->flags) {
      if ((message->qflags & QMGR_FORCE_EXPIRE) != 0) {
          expire_status = "force-expired";
      } else if (event_time() >= message->create_time +
           (*message->sender ? var_max_queue_time : var_dsn_queue_time)) {
          expire_status = "expired";
      ...
      msg_info("%s: from=<%s>, status=%s, returned to sender", ...
  ```
  The check runs **after** the delivery attempt, and only when
  `message->flags != 0`. Deferrals set that field: `qmgr_defer.c` 160 and
  `qmgr_deliver.c` 296, 347. It starts at 0 for each pass through the active
  queue (`qmgr_message.c` 176).
- **The clock is `create_time`**, read from the `c` record or attribute
  (`qmgr_message.c` 639-642). It falls back to the `T` arrival time only for
  Postfix < 2.3 files (888-890). `-H` keeps the original `create_time`, which is
  set when smtpd's cleanup created the file, so held time counts. `-r` gets a new
  `create_time` (cleanup_envelope.c 369-381), which restarts the clock.
  `HISTORY` 20060313 (lines 12035-12043) records why: "expiration and delivery are
  now controlled by the time when the cleanup server creates a queue file". Before
  that change, "'postsuper -r' could no longer manipulate the mail expiration
  schedule, so that mail 'on hold' could expire too soon".
- **The file's mtime does not matter for expiry.** In the deferred queue qmgr
  uses mtime only to skip files "with time stamps into the future"
  (`qmgr_active.c` 200-211). A file released with `-H` keeps its old mtime, so it
  is eligible at the **next deferred queue scan**. `postsuper` sends qmgr no
  trigger (no trigger or flush call in `postsuper.c`). Scans run every
  `queue_run_delay`, 300s by default (`proto/postconf.proto` 3548-3553).
  `postqueue -i <id>` "Schedule[s] immediate delivery of deferred mail with the
  specified queue ID" (`src/postqueue/postqueue.c` 43-50).
- **Version differences.** The expiry block is the same in `v3.0.0` and `v3.4.0`
  (`src/qmgr/qmgr_active.c` 438-442 at both tags: `if (message->flags) { if (event_time() >= message->create_time + ...`).
  Postfix 3.5 added only the `QMGR_FORCE_EXPIRE` branch for `postsuper -e/-f`
  (`HISTORY` 20200120 and 20200125, lines 24579-24602). The `-h` and `-H`
  expiry notes are worded the same in `v3.4.0` (`postsuper.c` 90, 106).
- **Inferred, unconfirmed:** "one attempt" means one pass through the active queue.
  If qmgr defers a recipient without contacting the transport, for example
  because its destination is marked dead after earlier failures, that also sets
  `message->flags`, and an over-age message would then expire without a real
  delivery attempt. This was not traced in the code in detail or tested.
- **This repo, mapped senders:** the attempt that counts is the `sender-rewrite`
  or `address-rewrite` pipe. If it succeeds, the re-injected copy is a new queue
  file with a fresh `create_time` (cleanup always writes its own), so Graph
  failures on that copy follow normal retry rules. If the pipe itself fails
  temporarily (`sender-rewrite.sh` exits 75 when re-injection fails), the old
  message is expired and returned.

## 3. Keeping the FILTER without immediate expiry

The sources describe **no** single command that both keeps the `L` record and
resets `create_time`.

- `-H` keeps the FILTER but keeps the old `create_time`.
- `-r` resets `create_time` but drops the FILTER and replaces it with the
  local-submission `content_filter`.
- `-f` / `-e` (Postfix 3.5+, `postsuper.c` 88-121) are the **opposite** of what is
  wanted. They mark the file as force-expired (group-execute bit,
  `postexpire()` 540-550). qmgr then assigns **no normal deliveries**: "do not
  assign normal deliveries because that would be undesirable especially with mail
  that was expired in the 'hold' queue" (`qmgr_message.c` 1550-1565). Without a
  defer log, recipients are sent to the `retry` service with
  `4.7.0 message is administratively expired` (1163-1175). The message is
  returned to the sender without delivery.
- **Touching the file's time does nothing for expiry.** qmgr reads `create_time`
  from the file content, and mtime only delays scanning (see 2). `postsuper -r`'s
  `utime()` serves pickup, which uses mtime for its "has been queued for N days"
  warning and the date in the `Received:` header it adds (`pickup.c` 333-343,
  388-391). Editing `create_time` inside a queue file is not a documented
  operation. **Not recommended, and not found in any source.**
- **Possible workaround, derived from the code, not documented as a procedure:**
  raise `maximal_queue_lifetime` (and `bounce_queue_lifetime`, which is clamped to
  it) before `-H`, and `postfix reload` so that qmgr reads the new value. The check
  compares against the live variable at each pass (`qmgr_active.c` 456-457). Then
  restore the setting after delivery. **Unconfirmed by experiment.**
- **Possible design alternative, not researched further:** carry the mapping in
  something qmgr computes at delivery time rather than an smtpd FILTER record, so
  that `-r` keeps it. The repo already does this for connector senders with
  `sender_dependent_default_transport_maps`. Per-client mapping (by IP or SASL
  account) depends on smtpd connection state, which `-r` cannot reproduce
  ("we don't have sufficient information to reproduce the exact same SMTP
  events", `HISTORY` 20060721, lines 12592-12600, said of Milters).

## What this means for README step 3d

Recommend **`postsuper -H`**. Do not recommend `postsuper -r`. For a sender mapped
by `config/client_senders` or by a `rewrite` in `config/sender_routes`, `-r` sends
the message from the **original** sender address instead of the mapped mailbox.
It also ends the hold without asking.

Suggested caveat wording, replacing "release it: sends it now":

```bash
docker compose exec postfix postsuper -H <queue-id>  # release it: sent within 5 minutes
docker compose exec postfix postqueue -i <queue-id>  # optional: send it right away
```

> A message held for longer than 5 days (Postfix's `maximal_queue_lifetime`) gets
> one delivery attempt when released. If that attempt fails temporarily, for
> example because Graph is busy, the message is returned to the sender at once
> instead of being retried. Don't use `postsuper -r` to release held mail: it
> drops the sender mapping from `config/client_senders` and `rewrite` routes, so
> the message would go out from the original sender address.
