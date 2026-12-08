# Postfix → Microsoft 365 relay for printers

A dockerized Postfix MTA that lets printers/scanners with **no modern auth
support** send mail through Microsoft 365. Printers connect either

- **without authentication**, if their IP is in `config/trusted_networks`, or
- **with a per-printer username/password** (SASL PLAIN/LOGIN on port 587 or 25;
  on 25 only from IPs outside `config/trusted_networks`).

**Sender lockdown:** only envelope senders listed in `config/allowed_senders`
are accepted — for every client, whitelisted or authenticated. Anything else is
rejected with `554`. So printers can *choose* a sender, but only from the
predefined list.

**Per-client mailboxes (optional):** a printer listed in
`config/client_senders`, by source IP or SASL account, always sends as its own
mailbox, whatever it has configured. Its MAIL FROM is not checked against the
list, because it is replaced by that mailbox. See [step 3a](#3a-optional-give-a-printer-its-own-mailbox).

**Per-address routes (optional):** an address listed in `config/sender_routes`
is accepted from any client and, in graph mode, posted via another mailbox
(one with Send As on that address) with its headers unchanged, sent by SMTP
through an Exchange inbound connector, or rewritten to another address first. See [step 3b](#3b-optional-route-a-sender-address-via-another-mailbox).

## Two outbound modes, one image

Outbound to Microsoft 365 there are two variants; pick one by starting the
matching compose file. The inbound policy, printer setup, and testing are
identical in both.

| | `docker-compose.graph.yml` (recommended) | `docker-compose.smtp.yml` |
|---|---|---|
| Transport | HTTPS: Graph `sendMail` per message (`POST /users/{envelope-sender}/sendMail`, or a route's mailbox) | SMTP submission to `smtp.office365.com:587` with XOAUTH2 (`sasl-xoauth2`) |
| Entra permission | None: `Application Mail.Send` is granted in Exchange Online instead | Office 365 Exchange Online → Application → `SMTP.SendAsApp` |
| Exchange setup | Service principal + scoped role assignment (RBAC for Applications) | Service principal + mailbox permission + SendAs grants, SMTP AUTH enabled on the mailbox |
| `.env` extras | — | `RELAY_MAILBOX` |
| SMTP AUTH at Microsoft | can stay disabled tenant-wide | must be enabled on the relay mailbox |

Both use app-only client credentials — no user password anywhere — and a small
refresher loop keeps the access token fresh.

## Setup

### 1. Entra ID app registration

1. Entra admin center → App registrations → New registration (e.g. `postfix-relay`).
2. API permissions → Add a permission →
   - **graph mode:** add **no** `Mail.Send` permission here. Step 2a grants it
     in Exchange Online, scoped to the relay's mailboxes. An Entra grant is
     tenant-wide and would make that scoping pointless.
   - **smtp mode:** *APIs my organization uses* → **Office 365 Exchange Online**
     → **Application permissions** → `SMTP.SendAsApp`
3. smtp mode: **Grant admin consent** for the added permission.
4. Certificates & secrets → New client secret → note the **value**.
5. Note the **Application (client) ID** and **Directory (tenant) ID**.

### 2a. Exchange Online for graph mode: scope what the app may send as

Grant `Mail.Send` only for the relay's mailboxes with
[RBAC for Applications](https://learn.microsoft.com/en-us/exchange/permissions-exo/application-rbac),
which replaces Application Access Policies. You need the Organization Management
role group. With the **Application ID** and **Object ID** from *Enterprise
applications* (not App registrations, which shows a different Object ID), in
Exchange Online PowerShell (`Connect-ExchangeOnline`):

```powershell
New-ServicePrincipal -AppId <CLIENT_ID> -ObjectId <ENTERPRISE_APP_OBJECT_ID> -DisplayName postfix-relay

# a group whose DIRECT members are every mailbox the relay may send as;
# members of nested groups are out of scope
$group = (Get-Group relay-senders@example.com).DistinguishedName
New-ManagementScope -Name "postfix-relay senders" -RecipientRestrictionFilter "MemberOfGroup -eq '$group'"

New-ManagementRoleAssignment -App <ENTERPRISE_APP_OBJECT_ID> -Role "Application Mail.Send" `
    -CustomResourceScope "postfix-relay senders"

# InScope must be True for a relay mailbox, False for any other
Test-ServicePrincipalAuthorization -Identity <CLIENT_ID> -Resource printers@example.com
```

An administrative unit works too: replace the scope and `-CustomResourceScope`
with `-RecipientAdministrativeUnitScope <ADMIN_UNIT_ID>`.

- **The scope only works if the app has no tenant-wide grant.** The two
  permission systems add up, so an Entra `Mail.Send` consent still lets the app
  send as anyone. If it was ever granted, remove it (App registration → API
  permissions → remove the permission, and revoke admin consent).
- **Changes take 30 minutes to 2 hours to apply** to a running app.
  `Test-ServicePrincipalAuthorization` bypasses that cache, so it can succeed
  while the relay still gets the old result.

Every address in `config/allowed_senders` must be a mailbox covered by that
scope. The relay posts to `/users/{envelope-sender}/sendMail`. For an address
that is not a mailbox in the scope, such as a group, give a scoped mailbox Send As
on it and route the address via that mailbox ([step 3b](#3b-optional-route-a-sender-address-via-another-mailbox)).
**Aliases (proxy addresses) don't work this way:** see step 3b.

### 2b. Exchange Online for smtp mode: register the service principal

With the app's enterprise-application **Object ID** and **App ID**:

```powershell
New-ServicePrincipal -AppId <CLIENT_ID> -ObjectId <ENTERPRISE_APP_OBJECT_ID>
Add-MailboxPermission -Identity printers@example.com `
    -User <ENTERPRISE_APP_OBJECT_ID> -AccessRights FullAccess

# SMTP AUTH must be enabled on the relay mailbox:
Set-CASMailbox -Identity printers@example.com -SmtpClientAuthenticationDisabled $false

# let the relay send as additional allowed_senders addresses:
Add-RecipientPermission scanner@example.com -Trustee printers@example.com -AccessRights SendAs
```

> M365 verifies the sender: mail from an address the relay mailbox has no
> SendAs right for is rejected by Microsoft even if this relay accepts it.

### 3. Configure and start the relay

```bash
cp .env.example .env                                    # fill in tenant/client/secret
cp config/allowed_senders.example config/allowed_senders
cp config/trusted_networks.example config/trusted_networks   # optional
cp config/client_accounts.example config/client_accounts     # optional
cp config/client_senders.example config/client_senders       # optional, see 3a
cp config/sender_routes.example config/sender_routes         # optional, see 3b
cp config/blocked_recipients.example config/blocked_recipients   # optional, see 3d

docker compose -f docker-compose.graph.yml up -d --build     # graph mode
# or: docker compose -f docker-compose.smtp.yml up -d --build (needs RELAY_MAILBOX)

docker compose -f docker-compose.graph.yml logs -f    # watch for "token-refresher: new access token"
```

#### Settings in `.env`

`.env.example` lists them all with comments. The relay checks each one at start
and refuses to start on a bad value, saying why in the log (`FATAL: ...`).
Changes need `docker compose up -d`.

| Setting | Default | What it does |
|---|---|---|
| `COMPOSE_FILE` | — | The compose file, which sets the outbound mode: `docker-compose.graph.yml` or `docker-compose.smtp.yml`. Needed by `update.sh` (step 5) |
| `TENANT_ID`, `CLIENT_ID`, `CLIENT_SECRET` | — (required) | The app registration from step 1 |
| `RELAY_MAILBOX` | — | smtp mode only (required there): the mailbox Postfix authenticates as (step 2b) |
| `POSTFIX_HOSTNAME` | `mailrelay.local` | The name the relay announces in HELO and in its self-signed certificate |
| `TLS_MIN_VERSION` | `TLSv1.2` | Oldest TLS version printers may use: `TLSv1`, `TLSv1.1`, `TLSv1.2` or `TLSv1.3` (step 4) |
| `MESSAGE_SIZE_LIMIT` | `50M` | Largest message the relay accepts, in bytes or with K or M, 1M to 150M ([Large scans](#large-scans)) |
| `HOLD_MAX_AGE` | `14d` | Held mail ([step 3d](#3d-optional-block-a-recipient)) older than this is deleted: like `14d`, `12h` or `30m`; `0` or `off` keeps it |
| `FAILURE_NOTICE_MAILBOX`, `FAILURE_NOTICE_SENDER` | — | graph mode: who receives failure notices, and the mailbox they are sent as. Both or neither ([Failure notices](#failure-notices)) |
| `FAILURE_NOTICE_ATTACH_MESSAGE` | `no` | graph mode: `yes` attaches the failed message to the notice |
| `GRAPH_CONCURRENCY` | `4` | graph mode: messages sent to Graph at once, 1 to 10. Graph allows 4 at once per mailbox; above that a burst from one sender gets `HTTP 429` (`MailboxConcurrency`) and waits for a retry |
| `CONNECTOR_HOST` | — | The tenant's MX host, required for `connector` lines in `config/sender_routes` (step 3c) |
| `CONNECTOR_PORT` | `25` | Port on `CONNECTOR_HOST` |
| `CONNECTOR_CLIENT_CERT` | `no` | `yes` shows the relay's certificate, for a connector that identifies the relay by certificate (step 3c) |
| `COMPOSE_PROFILES` | — | `letsencrypt` starts the certificate sidecar (step 4a) |
| `LETSENCRYPT_SERVER` | production | Let's Encrypt's staging server URL, for a first test (step 4a) |

### 3a. Optional: give a printer its own mailbox

Each line of `config/client_senders` maps a client to a mailbox:

```
192.168.10.21    scanner@example.com
printer-lobby    printers@example.com
```

- The relay **overwrites** the sender of a listed client: it replaces the
  envelope sender and the From header and removes any Sender header, whatever
  the printer sends. The printer's From display name is dropped too. Reply-To is
  left alone.
- A client **not** listed keeps today's behaviour: it chooses any sender from
  `allowed_senders`. With no entries the relay's policy is unchanged.
- If both an IP and an account match, the account wins. Among IP entries, the
  first match wins.
- Each mailbox must be in `allowed_senders` or routed in `sender_routes`
  (step 3b), each account in `client_accounts`,
  and an IP must be a valid address or CIDR. Otherwise the relay refuses to
  start, because a skipped line would let that client choose its own sender.
- The file grants no relay access: a listed IP still has to be in
  `config/trusted_networks` or authenticate.
- Each mailbox also needs what step 2a or 2b requires for any sender. In smtp
  mode that means a SendAs grant for `RELAY_MAILBOX`.
- IP matching needs the relay to see the printer's real source IP. Check for it
  in the `connect from` log lines, especially behind a Docker port mapping,
  where a proxy or NAT can replace it with a gateway address.

A mapped message appears in the log twice: under its first queue ID with
`relay=sender-rewrite`, then under a new ID with `from=<mailbox>`.

### 3b. Optional: route a sender address via another mailbox

For senders that can't be posted to Graph as themselves, such as an M365 group,
a shared mailbox kept out of the scope, or a foreign domain. Each line of
`config/sender_routes` lists one sender address:

```
reports@example.com    via relay@example.com
parts@example.com      via relay@example.com
alerts@example.com     connector
erp@supplier.example   rewrite erp@example.com via relay@example.com
```

- **`via <mailbox>`**: in graph mode the message is posted to
  `/users/<mailbox>/sendMail`. Envelope and headers stay as they are. Only the
  mailbox needs to be in the step 2a scope. If Graph refuses, the log line names
  both addresses: `graph-send: parts@example.com via relay@example.com: HTTP 403 ...`.
  What one tenant did in a live test (December 2026):
  - **Send As works:** the mailbox has Send As on the address (an M365 group,
    outside the scope). The recipient saw the original From, display name included.
  - **An alias does not:** the address is a proxy address of the mailbox, with
    `SendFromAliasEnabled` on for 18 minutes. Graph accepted it, but the
    recipient saw the mailbox's primary address and no display name. Whether
    the setting just hadn't applied yet is unknown. Use a separate shared
    mailbox with Send As instead of an alias.
- **`connector`**: sent by SMTP to the tenant's MX host through an Exchange
  inbound connector, envelope and headers unchanged, with no mailbox and no
  OAuth behind the sender. For addresses that should not be mailboxes. Works in
  both outbound modes. Setup in step 3c.
- **`rewrite <new-address>`**: the envelope sender and From become
  `<new-address>` and Sender is removed. Unlike step 3a, **the From display name
  is kept**. Reply-To is left alone. `<new-address>` must be in
  `allowed_senders` or have a route of its own. With `via <mailbox>` on the same
  line, it is posted via that mailbox.
- The route applies to the **final** envelope sender. So a rewrite target, a
  step 3a mailbox and `FAILURE_NOTICE_SENDER` are routed too if listed.
- A listed address is accepted at MAIL FROM **without a line in
  `allowed_senders`**, from every client that may relay. The file grants no
  relay access, and the `via` mailbox needs no line in `allowed_senders`.
- **A client mapping (step 3a) wins:** a mapped client sends as its mailbox,
  even with a listed address.
- Addresses match whole and regardless of case. There are no domain wildcards.
- The relay refuses to start on a bad line, an address listed twice, a rewrite
  to itself or to an address that is rewritten itself, a rewrite target that is
  neither allowed nor routed, two different `via` for the same address, an
  address sent both by `connector` and `via`, or `connector` lines without
  `CONNECTOR_HOST`.
- In smtp mode, `via` changes nothing: all mail authenticates as
  `RELAY_MAILBOX`, which needs SendAs on each address (step 2b). Rewrites and
  `connector` still apply.

A rewritten message appears in the log twice, as in step 3a, with
`relay=address-rewrite`.

### 3c. Optional: send through an Exchange inbound connector

For `connector` lines in `config/sender_routes`. The relay sends these senders'
mail by SMTP on port 25 to the tenant's MX host. Exchange accepts it through an
inbound connector of type OnPremises, as it would from an on-premises mail
server. In `.env`:

```bash
CONNECTOR_HOST=example-com.mail.protection.outlook.com   # the tenant's MX host
#CONNECTOR_PORT=25
#CONNECTOR_CLIENT_CERT=no    # yes: show the relay's certificate, for a certificate connector
```

- **TLS is required and verified:** the MX host must offer STARTTLS with a
  certificate for `CONNECTOR_HOST`, signed by a public CA. Otherwise the mail
  stays in the queue. No SASL is used, in either outbound mode.
- **The relay needs outbound port 25** to the internet. Many networks and cloud
  providers block it.
- **IPv4 first:** the relay tries the MX host's IPv4 addresses before its IPv6
  ones, so a host without IPv6 routing doesn't log `Network is unreachable` for
  every message.
- **Exchange identifies the relay** in one of two ways:
  - **By IP**, for a fixed public egress IP. That needs nothing in the relay.
    Microsoft relays to outside recipients only for senders in an accepted
    domain of the tenant.
  - **By certificate**, with `CONNECTOR_CLIENT_CERT=yes`. The relay then shows
    the certificate it serves itself (`config/tls` or Let's Encrypt, step 4). Its
    name must be in an accepted domain. A sender whose domain is not accepted,
    such as a supplier's address, can only be relayed this way.
    [Microsoft says](https://learn.microsoft.com/en-us/purview/exchange-online-uses-tls-to-secure-email-connections)
    the certificate needs no clientAuth EKU, which Let's Encrypt has left out
    since 2026. In a live test on one tenant (December 2026), Exchange accepted
    a Let's Encrypt certificate without that EKU and relayed to outside
    recipients.

In Exchange Online PowerShell, one of these. Microsoft may create a new
OnPremises connector disabled, so that support has to enable it:

```powershell
# by IP
New-InboundConnector -Name "postfix-relay" -ConnectorType OnPremises -SenderDomains * `
    -SenderIPAddresses 203.0.113.10 -RestrictDomainsToIPAddresses $true -RequireTls $true
# by certificate (the name in the relay's certificate, in an accepted domain)
New-InboundConnector -Name "postfix-relay" -ConnectorType OnPremises -SenderDomains * `
    -TlsSenderCertificateName relay.example.com -RestrictDomainsToCertificate $true -RequireTls $true
```

- **Exchange doesn't check the sender on this path:** a connector sender needs
  no mailbox, and Exchange sends whatever From it gets. `config/allowed_senders`,
  `config/sender_routes` and `config/trusted_networks` are the only check, so
  keep them tight.
- **Failures:** a recipient that Exchange refuses during the SMTP dialogue makes
  Postfix bounce. In graph mode the bounce becomes a failure notice, as for any
  other message ([Failure notices](#failure-notices)). A temporary failure stays
  in the queue and is retried. Exchange's own later non-delivery reports go to
  the envelope sender. For an address without a mailbox, nobody receives them.

In the log, a connector message shows `relay=` with the MX host and
`postfix/connector/smtp` lines, including `Verified TLS connection established`.

### 3d. Optional: block a recipient

`config/blocked_recipients` stops mail to listed recipients, even from an allowed
sender. Use it for mail a device or application sends correctly that should not
leave, for example until someone decides where it belongs. One address or domain
per line, then an action:

```
orders@example.net hold      # until the customer answers
old-supplier.example         # reject, the default
```

| Action | The sending device sees | The message |
|---|---|---|
| `reject` (default) | `550 5.7.1 <recipient>: Recipient address rejected: blocked by the relay` at `RCPT TO` | is never accepted for that recipient; the other recipients still get it |
| `hold` | success (`250`) | waits in the hold queue until you release or delete it |
| `discard` | success (`250`) | is dropped, and nobody is told |

- **The block applies to every client:** trusted IPs and authenticated printers,
  in both outbound modes, including connector senders.
- **`hold` and `discard` act on the whole message.** That is how Postfix handles
  them: a message to a held recipient and another recipient is held for both, and
  a discarded one is dropped for both. `reject` affects only the listed recipient.
- **A domain covers its subdomains:** `example.net` also blocks
  `user@mail.example.net`. A listed address blocks only that address.
- **`reject` tells the sender; the other two don't.** Prefer `reject`, unless the
  device or application can't cope with an error, for example a batch job that
  stops or retries forever.

Changes apply with `docker compose restart`. **Removing a line doesn't release
what it already held:** held messages stay until you release or delete them, or
until they expire (below), also across restarts.

To list held messages with their recipients, then read, release or delete one:

```bash
docker compose exec postfix postqueue -p             # held messages are marked with !
docker compose exec postfix sh -c "postqueue -j | jq -r 'select(.queue_name == \"hold\")
    | \"\(.queue_id) \(.sender) \([.recipients[].address] | join(\",\"))\"'"
docker compose exec postfix postcat -q <queue-id>    # read one
docker compose exec postfix postsuper -H <queue-id>  # release it
docker compose exec postfix postqueue -i <queue-id>  # and send it now, not at the next queue run
docker compose exec postfix postsuper -d <queue-id>  # delete it
```

- **Release with `-H`, one ID at a time.** Mail held longer than Postfix's
  queue lifetime (5 days) still gets one delivery attempt. Only if that attempt
  fails temporarily, for example with a Graph `429` or `503`, does the message go
  back to its sender instead of being retried. Postfix's manual suggests
  `postsuper -r` for long-held mail, but **don't use `-r` here**: in a test it
  dropped the sender rewrite of a client sender mapping (step 3a), so the
  message went to Graph under the printer's original sender. `rewrite` routes
  (step 3b) rely on the same mechanism.
- **Never release `ALL`.** `postsuper -H ALL` or `-r ALL` sends the whole backlog
  at once, including whatever a wrong entry collected.
- A released message is not checked against the list again, so it goes out even
  though its recipient is still listed.

**Held mail expires after `HOLD_MAX_AGE`** in `.env`: 14 days by default, written
like `14d`, `12h` or `30m`. `0` or `off` keeps held mail until someone acts. The
relay checks hourly, or twice per `HOLD_MAX_AGE` when that is shorter, deletes
anything older without telling the sender, and logs each one:

```
hold-expiry: deleted 4B2C61A0F3 from=<app@example.org> to=<orders@example.net> age=15d (HOLD_MAX_AGE=14d)
```

It also logs what is still held, at start and on every check, so a wrong entry
shows within the hour:

```
hold queue: 3 message(s), oldest 2d, by recipient: orders@example.net=3
```

The relay warns at start about a whole domain with `hold` or `discard`, where
a typo swallows the most mail without anyone noticing. In the log, a blocked
recipient shows `reject: RCPT`, `hold: RCPT` or `discard: RCPT` with `blocked by
the relay (config/blocked_recipients)`. A `hold` is logged before the message
has a queue ID, so find the ID with `postqueue -p`.

### 4. Point the printers at it

| Printer capability | Settings |
|---|---|
| No auth (IP in `config/trusted_networks`) | SMTP server = relay IP, port 25, no auth, no TLS needed |
| Username/password | Port 587 (or 25), STARTTLS if supported, PLAIN/LOGIN with an account from `config/client_accounts` |

Port 25 does not offer AUTH to a client in `config/trusted_networks`: it relays
without it, and some clients try AUTH whenever it is advertised and give up when
it fails (Windows `Send-MailMessage` with default credentials does). A trusted
client that should log in, for an account's sender mapping, uses port 587, which
offers AUTH to everyone.

The From/sender address on the printer must be one of `config/allowed_senders`,
unless the printer has a mapped mailbox (step 3a).

**TLS** is offered on ports 25 and 587 through STARTTLS, and is optional:

- **Certificate:** the relay uses a self-signed certificate by default, and a
  printer that checks certificates will refuse it. Get a real one through
  [Let's Encrypt](#4a-optional-a-lets-encrypt-certificate), or put your own in
  `config/tls/cert.pem` and `key.pem`, with a name matching the address the printer
  connects to. Don't import the self-signed certificate on a printer: a new one is
  generated whenever the container is recreated, such as by an update.
- **Renewing your own certificate:** replace the files in `config/tls/`. The relay
  loads them within 5 minutes, with no restart. A key that doesn't match its
  certificate is logged and ignored, and the current certificate stays in use.
- **Port 465 is not available:** a printer that only offers implicit TLS ("SSL/TLS"
  rather than STARTTLS) can't connect.
- **Versions:** the relay accepts TLS 1.2 and 1.3. It refuses TLS 1.0 and 1.1 on both
  ports, and that will affect older printers: in a live test, one real printer used
  TLS 1.0, and failed once it was refused, without falling back to plain text. TLS
  itself stays optional, so what a refused printer does next is up to the printer:
  another model may **send in plain text, password included**. Check each older
  printer after updating. A refused
  attempt logs `SSL_accept error from <client>`, and a printer that fell back has no
  `TLS connection established` line for its message.
- **A printer that can't do TLS 1.2:** set `TLS_MIN_VERSION=TLSv1` in `.env`, then run
  `docker compose up -d`. This applies to every client on both ports, though a client
  that supports newer versions still negotiates them. The accepted values are `TLSv1`,
  `TLSv1.1`, `TLSv1.2` and `TLSv1.3`.
- **Ciphers:** anonymous ciphers are refused. Older ones such as AES-CBC with SHA-1 are
  still accepted, because older printers may need them.
- **Which printers use TLS:** each TLS connection logs a line. A client with no
  such line sent in plain text.

  ```bash
  docker compose logs | grep 'TLS connection established'
  ```

### 4a. Optional: a Let's Encrypt certificate

A sidecar container obtains the certificate through a Cloudflare DNS challenge and
renews it. The relay needs no inbound access from the internet, and its name doesn't
have to resolve publicly. You need:

- `POSTFIX_HOSTNAME` in a public domain whose DNS is on Cloudflare
- printers that connect by that name, not by IP, so internal DNS must resolve it
- printers that trust ISRG Root X1, which some older ones don't

Certificates are published in public Certificate Transparency logs, so this makes
the relay's hostname public. Starting the sidecar also accepts the
[Let's Encrypt Subscriber Agreement](https://letsencrypt.org/repository/).

1. In Cloudflare, create an API token with one permission, **Zone > DNS > Edit**,
   limited to the zone containing `POSTFIX_HOSTNAME`.
2. Store it in `cloudflare.ini`, not in `.env`, because the relay receives everything
   in `.env`:

   ```bash
   cp cloudflare.ini.example cloudflare.ini
   chmod 600 cloudflare.ini
   # add the token to cloudflare.ini
   ```

3. Add these lines to `.env` and start the sidecar. Remove `config/tls/` first if you
   have it, because the relay refuses to start with both. The staging server issues
   an untrusted test certificate, without using up production limits:

   ```bash
   COMPOSE_PROFILES=letsencrypt
   LETSENCRYPT_SERVER=https://acme-staging-v02.api.letsencrypt.org/directory
   ```

   ```bash
   docker compose up -d
   ```

4. Within about 6 minutes the relay logs
   `TLS certificate: installed a new one from Let's Encrypt`. Until then it serves
   the self-signed certificate. Mail keeps flowing either way.
5. Switch to production: remove the `LETSENCRYPT_SERVER` line from `.env`, then delete
   the staging certificate, because certbot would otherwise keep it until it's due:

   ```bash
   docker compose exec certbot certbot delete --non-interactive --cert-name <POSTFIX_HOSTNAME>
   docker compose up -d
   ```

   The relay serves its self-signed certificate until the new one arrives, about 6
   minutes. Mail keeps flowing, but a printer that checks certificates fails during
   that time, so pick a quiet moment. This gap only happens here: normal renewals swap
   the certificate directly.

The sidecar checks every 12 hours and renews when due, and the relay then loads the
new certificate with no restart. A failed attempt is logged by the sidecar and retried
after an hour, and the relay keeps its current certificate. From 14 days before expiry
the relay logs a daily warning, so watch for this line:

```bash
docker compose logs | grep 'WARNING: the TLS certificate'
```

### 5. Updating

```bash
bash update.sh
```

This runs `git pull --ff-only`, rebuilds on a fresh base image, restarts the
container if anything changed, and shows the container's status. `.env`, your
files in `config/` and the mail queue are kept. It rebuilds even when the repo has
no new commits, so running it also picks up a newer base image.

`update.sh` needs to know your outbound mode, so `.env` must name the compose
file. Use one of these lines:

```bash
COMPOSE_FILE=docker-compose.graph.yml   # graph mode
COMPOSE_FILE=docker-compose.smtp.yml    # smtp mode
```

**Clone from before `update.sh` existed:** add the line above to `.env`, then:

```bash
git pull --ff-only
bash update.sh
```

**Following a branch:** `update.sh` updates whichever branch the clone is on, and
ignores new commits on any other branch. To test a branch:

```bash
git fetch origin
git switch <branch>
bash update.sh
```

**Back to `main`,** once the branch is merged (before that, `main` may lack
changes you are relying on):

```bash
git fetch origin --prune
git switch main
bash update.sh
git branch -d <branch>     # optional
```

If the pull can't be done cleanly, `update.sh` stops before it builds anything,
and the running relay is left as it was:

| Situation | What you see | What to do |
|---|---|---|
| Branch was force-pushed | `Not possible to fast-forward` | `git reset --hard origin/<branch>`, which discards local commits and edits to tracked files |
| Branch was deleted on GitHub | `no such ref was fetched` | Switch back to `main` as above |
| Tracked file edited locally | An error naming your local changes | `git diff` to review, then `git checkout -- <file>` to discard |
| No branch checked out | `You are not currently on a branch` | `git switch main` |

## Files

| File | Purpose |
|---|---|
| `.env` | Tenant/app credentials, hostname, `COMPOSE_FILE` and the optional settings: see [Settings in `.env`](#settings-in-env) |
| `update.sh` | Pulls, rebuilds and restarts a deployed relay |
| `docker-compose.graph.yml` / `docker-compose.smtp.yml` | Same relay, outbound mode baked in via `OUTBOUND_MODE` |
| `config/allowed_senders` | Sender whitelist (one address per line) — **required** |
| `config/trusted_networks` | Optional IPs/CIDRs that may relay without authentication (one per line) |
| `config/client_accounts` | Optional `user password` lines for SASL accounts |
| `config/client_senders` | Optional `client mailbox` lines giving a printer its own sender (step 3a) |
| `config/sender_routes` | Optional per-address lines: post via another mailbox, send through the Exchange connector, or rewrite the sender (steps 3b, 3c) |
| `config/blocked_recipients` | Optional recipients (addresses or domains) the relay refuses, holds or drops mail for (step 3d) |
| `config/tls/cert.pem` + `key.pem` | Optional real TLS cert (self-signed otherwise, see step 4) |
| `cloudflare.ini` | Optional Cloudflare token for the Let's Encrypt sidecar (step 4a), mounted only into the sidecar |
| `postfix/main.cf.tmpl`, `postfix/master.cf` | The Postfix policy — rendered/copied at startup, linted with `postfix check` |
| `scripts/entrypoint.sh` | Container start: renders the Postfix config, runs the mode adapter's `setup`, starts the token refresher and Postfix |
| `scripts/config-tables.sh` | The one reader of `config/`: checks each file and turns it into Postfix tables, SASL accounts and the sender policy |
| `scripts/outbound-graph.sh` / `scripts/outbound-smtp.sh` | Outbound-mode adapters: each owns its mode's Postfix config, aux services, OAuth scope, and token store |
| `scripts/graph-send.sh` | graph mode pipe transport: posts one queued message to Graph `sendMail`, as the envelope sender or the mailbox it is routed via |
| `scripts/failure-notice.sh` | graph mode: turns a Postfix bounce into the plain text failure notice that `graph-send.sh` posts |
| `scripts/graph-size-test.sh` | graph mode: sends real test mails to find which scan sizes Microsoft accepts |
| `scripts/tls-cert.sh` | Chooses the certificate Postfix serves and loads a new one when it changes |
| `scripts/letsencrypt-renew.sh` | Runs in the certbot sidecar: obtains and renews the Let's Encrypt certificate. `.dockerignore` keeps it out of the relay image |
| `scripts/sender-rewrite.sh` | Pipe transport for mapped clients and rewritten addresses: overwrites the sender, then re-injects the message |
| `scripts/fetch-token.sh` | One-shot Entra ID token fetch; hands the token to the mode adapter (used at startup and by the refresher loop) |
| `scripts/hold-expiry.sh` | Background loop: deletes held mail older than `HOLD_MAX_AGE` and logs what is still held (step 3d) |
| `scripts/token-refresher.sh` | Background loop: calls `fetch-token.sh`, sleeps until well before expiry, repeats |

Everything is rendered at container start. Changes in `config/` are applied by
`docker compose restart`, except `config/tls/`, which is loaded by itself. Changes in `.env` need `docker compose up -d`, because
Docker only reads that file when it creates the container.


## Delivery semantics (graph mode)

- Graph delivers to the recipients in the **MIME headers**; envelope
  recipients missing from To/Cc (e.g. a printer's BCC) are added as a `Bcc`
  header, which Exchange honors and strips.
- Graph errors map to queue behavior: `429`/`5xx` and network failures are
  **deferred and retried**, other `4xx` (e.g. access denied by the scope above)
  **fail the message**. See [Failure notices](#failure-notices).
- **At most `GRAPH_CONCURRENCY` messages (default 4) go to Graph at once.**
  Graph allows 4 concurrent requests per mailbox, so a burst from one sender,
  like a script mailing 15 users in one second, stays inside the limit instead
  of drawing `429 ApplicationThrottled` ("MailboxConcurrency") retries.
- **A `504` can mean the message was sent anyway.** Microsoft's gateway answers
  `504` after 30 seconds while `sendMail` may still complete behind it. In live
  tests (December 2026) it went both ways: one message arrived anyway, so the
  retry delivered it a second time, and another did not arrive. The relay still retries, because bouncing could lose a message that was
  never sent. The log says so: `HTTP 504 from Graph, deferring - Graph may
  already have sent it, a retry can deliver it twice`. Mail sent through the
  Exchange connector (step 3c) can't have this problem.
- Sent mail lands in the sending mailbox's **Sent Items** (Graph default).

### Large scans

The relay accepts messages up to 50 MB. To change that, set `MESSAGE_SIZE_LIMIT`
in `.env`, in bytes or with K or M (`30M`), from 1M to 150M, then run
`docker compose up -d`. The limit applies to the message as the printer sends it,
attachments already base64-encoded. In graph mode a failure notice with
`FAILURE_NOTICE_ATTACH_MESSAGE=yes` attaches messages up to the same size.

A printer sending a larger message gets `552` from the relay right away (at `MAIL
FROM` if it announces the size, otherwise after the data), so the printer reports
the failure itself. A refusal from Graph comes only after the relay has accepted
the message, so the printer never hears of it; the relay can only send a failure
notice. A limit no higher than what Graph delivers keeps oversize scans on the
first path.

What Graph delivers depends on the tenant and the sending mailbox. In live tests:

| Attachment | Message | Graph request | Result |
|---|---|---|---|
| 1 to 10 MB | up to about 14 MB | up to 19 MB | delivered (tenant A, November 2026) |
| 25 MB | 35.9 MB | 47.8 MB | delivered (tenant B, December 2026) |
| 30 MB | 43.0 MB | 57.4 MB | delivered (tenant B) |
| 50 MB | 71.7 MB | 95.7 MB | refused: `400 ErrorMessageSizeExceeded` (tenant B) |

Microsoft's documented 4 MB limit on Graph write requests did not apply to
`sendMail`. The 50 MB refusal came from the sending mailbox's submission limit
(`MapiExceptionMaxSubmissionExceeded`), so the ceiling lies somewhere between 43
and 71.7 MB on that tenant, and may differ on others or at the receiving end.

**Set the limit by message size, not scan size.** A scan is base64-encoded in the
MIME message, so the message is about 1.4x the scan (the Graph request about 1.9x),
and `MESSAGE_SIZE_LIMIT` counts the message: with `30M`, the largest scan that gets
through is about 21 MB. To let 30 MB scans through on tenant B, `43M` would be
needed.

A message Graph refuses fails instead of retrying, and is logged with its sizes.
A size refusal seen so far is `HTTP 400 from Graph, bouncing (message ... bytes,
request ... bytes)` with `ErrorMessageSizeExceeded` in the response. A `413` would
be logged as `graph-send: MESSAGE TOO LARGE`.

To check other sizes, send test mails (real ones, to a mailbox you can check):

```bash
docker compose -f docker-compose.graph.yml exec postfix \
    graph-size-test.sh printers@example.com you@example.com 10 20 30   # attachment MB
```

## Failure notices

The printer never learns of a failure once the relay has accepted the message, so
failures need somewhere to go. In graph mode, set both of these in `.env`:

```bash
FAILURE_NOTICE_MAILBOX=it@example.com         # receives the notices
FAILURE_NOTICE_SENDER=no-reply@example.com    # sends them
FAILURE_NOTICE_ATTACH_MESSAGE=no              # optional, yes attaches the failed message
```

- The sender must be a mailbox in the app's scope (step 2a). It doesn't need to be
  in `allowed_senders`. The recipient can be any address.
- A notice is plain text with the queue ID, sender, decoded subject, failed recipients and
  failure reason, including Graph's error. It contains the message's content only
  with `FAILURE_NOTICE_ATTACH_MESSAGE=yes`.
- With that setting, the failed message is attached, so the recipient sees any scans
  it contains. Outlook shows it as a `.msg` named after the message's subject. If Graph refuses the notice with the
  attachment, for example because the message was too large, the relay sends the
  notice again without it and says so in the text.
  Plain text is required: in a live test, Graph accepted Postfix's usual
  `multipart/report` bounce format, but Exchange routed it back to the sending
  mailbox's Inbox instead of its recipient. So a `2xx` from Graph, or a copy in Sent
  Items, doesn't prove delivery.
- Without these settings, or if a notice itself is refused, the only record is the
  log. Each such notice is logged as `graph-send: FAILURE NOTICE NOT SENT`, with the
  original message's queue ID and the failed recipients:

```bash
docker compose logs postfix | grep -E 'status=bounced|FAILURE NOTICE'
```

A notice that was sent shows up in the log as `from=<>` and `status=sent`, with the
**failed message's sender** in `to=`, not `FAILURE_NOTICE_MAILBOX`. The relay swaps
the recipient after Postfix logs that address, so check the mailbox itself to confirm
arrival.

Postfix's notices to the postmaster are only ever logged, because their SMTP
transcript can contain printer credentials.

smtp mode ignores these settings. Notices go to Microsoft with an empty sender
through the relay mailbox, and whether Microsoft accepts them is **not yet tested**.

## Security notes

- The relay accepts mail **only** from `config/trusted_networks` IPs or authenticated
  clients, and **only** with whitelisted or mapped senders — it is not an open relay,
  but still: run it on an internal network, don't expose port 25 to the internet.
- Auth on port 25/587 permits plaintext passwords because most printers can't
  do STARTTLS; treat printer passwords accordingly (LAN-only).
- graph mode: the app can send as anyone in the tenant if it has an Entra
  `Mail.Send` consent or an unscoped role assignment. Follow step 2a and check
  it with `Test-ServicePrincipalAuthorization`.
- The relay checks only the **envelope** sender, so a printer without a mapped
  mailbox can put any address in the **From header**. In a live test in graph mode,
  Microsoft refused a From outside the app's scope with a `403`, and the message
  failed. A From naming a second mailbox **inside** the scope is **not yet tested**.
  Clients with a mapped mailbox (step 3a) are not affected, because their From is
  overwritten.
- `connector` senders (step 3c) don't have that limit: Exchange checks neither
  envelope nor From on an inbound connector. A client that may use a connector
  sender can put any address in the From header, including other people's
  addresses in the tenant. Allow those senders only from clients you trust.
- The Cloudflare token can edit DNS for its whole zone. It's only in `cloudflare.ini`
  and the sidecar's volume, never in the relay. The relay does mount the volume
  read-only for the certificate, which also holds certbot's Let's Encrypt account key.
- smtp mode: Microsoft is retiring Basic Auth for SMTP submission through
  2026; XOAUTH2 as used here is the supported replacement path.

## Testing

- `./test/graph-send.test.sh` — unit tests for the Graph delivery script
  against a local mock endpoint (needs bash, curl, python3), including a few
  failure notices end to end.
- `./test/failure-notice.test.sh` — unit tests for building a failure notice: a
  bounce goes in, MIME comes out, with no mock.
- `./test/sender-rewrite.test.sh` — unit tests for the sender rewrite, with a
  stub `sendmail`.
- `bash test/token.test.sh` — unit tests for fetching and refreshing the token
  against a local mock endpoint, with a stub adapter and a stub `sleep` (needs bash,
  curl, python3, jq): every failure path exits 1 and keeps the client secret and
  the token out of the log, and both stay off any command line.
- `./test/tls-cert.test.sh` — unit tests for choosing the certificate, with real
  `openssl` and a stub `postfix`, no Docker: source order, every FATAL, mismatches,
  what the watcher does on a pass, expiry warnings and the self-signed rules.
- `./test/config.test.sh` — tests for the config reader, with each case's files
  written inline: the tables, the SASL accounts and every FATAL, including CRLF,
  a missing final newline and comment-only files. Needs Docker: it builds the
  relay image and runs in one throwaway container, with no stack, because
  `postmap` and `saslpasswd2` exist only there.
- `./test/smtp-dialogue.sh` — response-driven SMTP driver used by the smoke
  test (each command is sent when the previous reply completes; no sleeps).
- `./test/smoke.sh` — boots an isolated stack per outbound mode (mock
  Entra/Graph endpoints, fixture config) and replays SMTP dialogues against
  ports 25/587: sender whitelist enforcement (also for authenticated
  clients), relay denial for untrusted IPs, and printer SASL login, in both
  modes. In graph mode an accepted message is additionally followed
  end-to-end to the mock Graph `sendMail` endpoint; the real
  `smtp.office365.com` leg of smtp mode needs real credentials and is not
  covered. A bad config file is shown to stop a real boot, for each of the
  entrypoint's two calls to the config reader; `config.test.sh` has every other
  rule. Separate stacks cover per-client mailboxes: followed to the mock Graph
  in graph mode, and to the queue, with delivery held, in smtp mode. Further stacks
  cover TLS certificates: your own served to a client, renewed on disk with a real
  `postfix reload`, a bad pair stopping a real boot, and the real certbot sidecar
  against Pebble, Let's Encrypt's test server, with a mock Cloudflare API
  (`test/mock-cloudflare.py`). `tls-cert.test.sh` has every other certificate rule.
  Run part of it with `./test/smoke.sh <section>...`: `graph`, `notice-attachment`, `trusted-networks`, `bad-config`, `graph-mapped`, `older-tls`, `certificates`, `letsencrypt`, `smtp`, `smtp-mapped`.

Everything in this section runs against mocks. It proves what the relay sends, not what
Microsoft does with it. **Not yet proven against a real tenant:**

- attachments above 10 MB, and the status code Graph uses to refuse by size
- a From naming a second mailbox inside the app's scope
- whether a real printer checks the relay's certificate. Printers have connected over
  TLS with a production Let's Encrypt certificate, but the log can't show whether
  they checked it
- all of smtp mode's connection to `smtp.office365.com`, including SendAs and
  failure notices

Tested live once in graph mode, on one tenant (November 2026): a send under RBAC for
Applications with no Entra `Mail.Send` consent, refusal of a sender outside the
scope, attachments up to 10 MB, refusal of a From outside the scope, delivery as a
mapped mailbox, and a real failure producing a notice that arrived, both without the
message's content and with it attached.

### Continuous checks

- **`.github/workflows/ci.yml`** — runs shellcheck and the test scripts on
  every push to `main` and every pull request.
- **`.github/workflows/upstream-drift.yml`** — weekly, and on demand: rebuilds
  the image with `--no-cache --pull` and runs the same tests. The repo does not
  change between runs, so a failure means the *outside* moved — a new
  `debian:trixie-slim`, a changed Debian package, sasl-xoauth2, or Microsoft.
  A failing run opens (or comments on) an `upstream-drift` issue.
- **`renovate.json`** — Renovate watches the container images, the GitHub
  Actions, and the `SASL_XOAUTH2_VERSION` build arg, and files PRs. The Debian
  base image is deliberately excluded: moving to the next Debian release is a
  decision, not a routine bump. `ignorePaths` is overridden because
  `config:recommended` skips `**/test/**` by default, and `test/compose.*.yml`
  is the only place this repo pins an image (`python:3-alpine`). Renovate needs
  its GitHub App installed on the repository; it then keeps a Dependency
  Dashboard issue up to date.

## Troubleshooting

```bash
docker compose -f docker-compose.graph.yml logs -f   # postfix + token refresher (+ graph-send/sasl-xoauth2 errors)
docker compose -f docker-compose.graph.yml exec postfix postqueue -p   # stuck mail
```

graph mode:

- `graph-send: HTTP 401 ... bouncing` → token rejected: admin consent missing
  or wrong tenant/client/secret.
- `graph-send: HTTP 403 ErrorAccessDenied` → the sender mailbox, or the address
  in the message's From header, is not in the scope, or there is no
  `Application Mail.Send` role assignment (step 2a). Check with
  `Test-ServicePrincipalAuthorization -Identity <CLIENT_ID> -Resource <mailbox>`;
  a recent change can take up to 2 hours to reach the relay.
- `graph-send: MESSAGE TOO LARGE` → see [Large scans](#large-scans).
- `graph-send: FAILURE NOTICE NOT SENT` → a message failed, and this is the notice
  that could not go out. See [Failure notices](#failure-notices).
- `graph-send: HTTP 404` → envelope sender is not a mailbox in the tenant.
- Mail stuck in the queue with `deferred` → check the logs for
  `graph-send: HTTP 429/5xx` (throttling/outage) or token fetch failures.

smtp mode:

- `535 5.7.3 Authentication unsuccessful` from Microsoft → service principal
  not registered / no mailbox permission / SMTP AUTH disabled on the mailbox
  (step 2b), or admin consent missing (step 1).
- Sender rejected by Microsoft (`SendAsDenied`) → missing `Add-RecipientPermission`.

both modes:

- `554 ... Sender address rejected: Access denied` on the relay → sender not in
  `config/allowed_senders`.
- `FATAL: /config/client_senders: ...`, `FATAL: /config/sender_routes: ...` or
  `FATAL: /config/trusted_networks: ...` at startup → fix the named line.
- `FATAL: /config/allowed_senders ...` at startup → the file holds no address, so
  the relay would reject every sender.
- `554 5.5.0 Error: SMTP protocol synchronization` → the client sent before the
  relay's reply arrived: before the banner, or commands together before `EHLO`
  offered PIPELINING. This is Postfix's default protection
  (`smtpd_forbid_unauth_pipelining`). No real printer has been seen doing this
  yet. If one does, add `smtpd_forbid_unauth_pipelining = no` to
  `postfix/main.cf.tmpl`.
