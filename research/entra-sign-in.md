# Entra sign-in for the dashboard sidecar

Research for issue #11 (map #10). Researched 2026-12-04, reading only: no tenant was
touched. Facts carry a link to the source that owns them. **Unconfirmed** marks
anything no primary source settled. Hostnames and IDs are examples.

## Answer in short

- **Use a second app registration** for the dashboard, with no application
  permissions. Don't reuse the relay's registration. If the relay's secret leaks,
  anyone can send mail as the relay's mailboxes, from anywhere. If the dashboard's
  secret leaks, the attacker gets very little (see [Blast radius](#1-reuse-or-a-second-registration)).
- **Redirect URI:** `https://<POSTFIX_HOSTNAME>:<port>/<callback path>`, platform
  **Web**. Entra accepts any `https` URI. It never connects to that URI, because
  the browser carries the response there, so an internal-only host works. The port
  is part of the match.
- **Group restriction:** the app checks the group's object ID in the ID token's
  `groups` claim (Token configuration → Security groups). If the claim overflows,
  it asks Graph `POST /me/checkMemberGroups`, which needs only delegated
  `User.Read`. With Entra ID P1/P2 the operator can also set **Assignment
  required** and assign the group, so that Entra itself refuses non-members. App
  roles add nothing for one role.
- **Image size:** an OIDC library inside the dashboard costs about 1.5 MB (Go) or
  about 22-25 MB (Python). An oauth2-proxy container costs about 21 MB compressed
  and 70 MB on disk. oauth2-proxy also loads its TLS certificate only at start.

## 1. Reuse or a second registration

### What each secret can do

| | Relay registration (README step 1, 2a) | Dashboard registration (proposed) |
|---|---|---|
| Credential use | client credentials, no user | auth code flow for a signed-in user |
| Application permissions | `Application Mail.Send` through Exchange RBAC, scoped to the relay's mailboxes (graph mode), or `SMTP.SendAsApp` (smtp mode) | none |
| Delegated permissions | none needed | `openid`, `profile`, `User.Read` |
| What a leaked secret gives | tokens that can **send mail as every scoped mailbox**, from any network | app-only tokens without a `roles` claim, and so no Graph data (see below) |

- In the client credentials flow, a secret plus a client ID is enough for a token.
  No user takes part, and the token carries the application permissions the app
  holds. [client credentials flow](https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-client-creds-grant-flow)
- Entra "doesn't require that applications be authorized to get tokens for
  another application. Thus, app-only tokens can be issued without a `roles`
  claim." [same page, "Controlling tokens without the roles claim"](https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-client-creds-grant-flow#controlling-tokens-without-the-roles-claim)
  So a leaked dashboard secret still yields tokens. Graph only does what a token's
  permissions allow, so a token with no roles can't read or send anything.
  *(Inference from the permission model, not tested against a tenant.)*
- A leaked dashboard secret can't steal sign-ins on its own either. Entra only
  sends codes to registered redirect URIs
  ([reply-url](https://learn.microsoft.com/en-us/entra/identity-platform/reply-url)),
  and here that is an internal host.

### Other reasons for a second registration

- **The relay receives all of `.env`.** The compose file passes it with
  `env_file: .env` (`docker-compose.graph.yml`), and README step 4a already keeps
  the Cloudflare token out of `.env` for that reason. A shared registration would
  put the relay's Mail.Send secret into the dashboard container: a web-facing
  process with more code and more attack surface than Postfix's token helper.
- **Separate lifecycles.** Each secret rotates and gets revoked on its own. A
  dashboard incident never stops mail.
- **The relay's registration stays daemon-only.** Reusing it would add a Web
  redirect URI and user sign-in to an app that holds Mail.Send. Mixing the two makes
  "does this app have a tenant-wide grant?" (README step 2a) harder to audit.
- **Cost to the operator:** about five more minutes in the Entra admin center
  (see [§4](#4-what-the-operator-configures)).

### Secret or certificate

- Microsoft recommends a certificate over a client secret for production. A
  secret lasts at most 24 months, and Microsoft recommends less than 12.
  [how-to-add-credentials](https://learn.microsoft.com/en-us/entra/identity-platform/how-to-add-credentials)
- A confidential web app can redeem the code with `client_secret` or with a
  `client_assertion` signed by a certificate.
  [auth code flow, "Redeem a code"](https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-auth-code-flow#redeem-a-code-for-an-access-token)
- **Don't use the relay's TLS certificate** as the credential. A Let's Encrypt
  certificate is replaced at each renewal, and every new one would have to be
  uploaded to Entra. The self-signed one is regenerated whenever the container is
  recreated (README step 4).
- **v1 suggestion:** a client secret, for simplicity. A certificate credential is
  the upgrade path: the dashboard would generate a key pair once and the operator
  would upload the `.pem`. Whether the chosen library can sign client assertions is
  **unconfirmed**. MSAL can. For go-oidc and x/oauth2 it wasn't checked.

## 2. Redirect URI on an internal-only host

Facts from [Redirect URI best practices and limitations](https://learn.microsoft.com/en-us/entra/identity-platform/reply-url):

- "Redirect URIs must begin with the scheme `https`, with exceptions for some
  localhost redirect URIs." `http://` is valid only for `localhost`, so
  `http://contoso.com/abc/response-oidc` is invalid.
- The port is ignored only for localhost. "In all other cases, the port component
  is *not* ignored when matching redirect URIs." So the registered URI must name
  the dashboard's port, for example `https://mailrelay.example.com:8443/...`.
- Redirect URIs are case-sensitive, at most 256 characters, may not contain the
  characters `! $ ' ( ) , ;`, and don't support internationalized domain names.
  Single-tenant apps may use query parameters.
- A server-side web app registers its URI under the **Web** platform.
- The request's `redirect_uri` "must exactly match one of the redirect URIs you
  registered."
  [auth code flow](https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-auth-code-flow)

**Entra never connects to the redirect URI.** In the authorization code grant,
the authorization server "redirects the user-agent back to the client"
([RFC 6749 §4.1](https://datatracker.ietf.org/doc/html/rfc6749#section-4.1)).
Entra returns the response "at the indicated `redirect_uri`, using the method
specified in the `response_mode` parameter" (`query` or `form_post`)
([auth code flow](https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-auth-code-flow)).
Only the user's browser has to reach the dashboard. The dashboard has to reach
`login.microsoftonline.com`, for the token endpoint and the signing keys, and the
relay already needs outbound access there.

**TLS with the relay's certificate.** The browser, not Entra, checks the
certificate, so the dashboard's name must match the certificate:

| Relay certificate (README step 4/4a) | What the browser shows | Fit for sign-in |
|---|---|---|
| Let's Encrypt (`POSTFIX_HOSTNAME` in a public zone, resolved internally) | trusted | best: the redirect URI uses `POSTFIX_HOSTNAME` |
| Own certificate in `config/tls` | trusted if the company CA is | good, for the name in the certificate |
| Self-signed (default) | a warning, accepted by hand. A new certificate on every container recreate brings the warning back | works, but is rough |

Where the active certificate lives today: the relay writes it to
`/etc/postfix/cert.pem` inside its own container (`scripts/tls-cert.sh`), not on a
shared volume. How the dashboard gets it, and picks up renewals, belongs to the
map's *Shared volume contract*.

**Unconfirmed:**
- Whether Entra accepts single-label hosts (`https://mailrelay/...`) or non-public
  suffixes such as the default `mailrelay.local`. The documented rules are about
  the scheme only, and no primary source says either way. Recommend a fully
  qualified name in a domain the organisation owns (`mailrelay.example.com`) and
  test the redirect URI in the admin center before writing it into the README.

## 3. How group membership reaches the app

### Options

**(a) `groups` claim in the ID token.** App registration → Token configuration →
Add groups claim, or `groupMembershipClaims` in the manifest
([optional claims](https://learn.microsoft.com/en-us/entra/identity-platform/optional-claims#configure-groups-optional-claims)):
- `SecurityGroup`, `DirectoryRole`, `All` (security groups, directory roles and
  distribution lists), or `ApplicationGroup` (only the groups assigned to the app).
- The claim holds group object IDs by default. Names (`cloud_displayname`) are
  available only with `ApplicationGroup`. So the dashboard is configured with the
  group's **object ID**, which is also stable across renames.
- At most "200 for JWT, including nested groups". The claim is transitive.
- **Overage:** above 200 the `groups` claim is left out, and the token carries
  `_claim_names: {"groups": "src1"}` with a Graph endpoint in `_claim_sources`
  ([ID token claims, Groups overage claim](https://learn.microsoft.com/en-us/entra/identity-platform/id-token-claims-reference#groups-overage-claim)).
  The claims table also lists `hasgroups`, which means "use the Microsoft Graph
  API to determine the user's groups".
- Microsoft recommends "Groups assigned to the application" (`ApplicationGroup`)
  for large organisations, because of the overage limit
  ([optional claims](https://learn.microsoft.com/en-us/entra/identity-platform/optional-claims#configure-groups-optional-claims)).
  It needs group assignment (option c), and so P1/P2.

**(b) Graph lookup.** `POST /me/checkMemberGroups` with up to 20 group IDs. The
check "is transitive", and for the signed-in user it needs only **delegated
`User.Read`**
([checkMemberGroups](https://learn.microsoft.com/en-us/graph/api/directoryobject-checkmembergroups?view=graph-rest-1.0)).
`GET /me/transitiveMemberOf` needs the same
([transitiveMemberOf](https://learn.microsoft.com/en-us/graph/api/user-list-transitivememberof?view=graph-rest-1.0)).
A group with hidden membership is checked only if the signed-in user is a member.
That is fine, because this check is about the user's own membership.

**(c) Assign the group to the enterprise app, with "Assignment required".**
[what-is-access-management](https://learn.microsoft.com/en-us/entra/identity/enterprise-apps/what-is-access-management#requiring-user-assignment-for-an-app),
[assign-user-or-group-access-portal](https://learn.microsoft.com/en-us/entra/identity/enterprise-apps/assign-user-or-group-access-portal):
- With assignment required, "only those users you assign to the application …
  are able to sign in", so Entra refuses everyone else.
- **Group-based assignment requires Microsoft Entra ID P1 or P2.** Which Microsoft
  365 plans include P1 is **unconfirmed** here: check the plan's service list.
- **Nested groups are not supported:** "The assignment doesn't cascade to nested
  groups." Users must be direct members.
- With assignment required, users can't consent for themselves, so an admin must
  grant tenant-wide consent.
- Without assignment required, any user in the tenant can complete the Entra
  sign-in. The app's own check is then the only gate.

**(d) App roles assigned to the group.** A role defined on the registration (for
example `Dashboard.Read`, allowed member type Users/Groups) and assigned to the
group shows up in the `roles` claim
([app roles](https://learn.microsoft.com/en-us/entra/identity-platform/howto-add-app-roles-in-apps)).
Assigning a role to a group is the same group assignment as (c), so it needs
P1/P2 and doesn't follow nested groups. It adds value when there are several roles.
The map settled on one role ("every signed-in user sees everything"), so this is
(c) with an extra step.

### Recommendation

1. **The app always checks.** Configure the claim with `SecurityGroup` and compare
   `DASHBOARD_ENTRA_GROUP_ID` with the `groups` claim. If `_claim_names.groups` or
   `hasgroups` is present, call `POST /me/checkMemberGroups` once with that ID,
   using the access token from the same sign-in (scope `User.Read`). If the call
   fails, **fail closed** and say why on the page. This works in every licence
   tier, follows nested groups, and can't be fooled by overage.
2. **Optionally, with P1/P2, Entra checks too:** set Assignment required to Yes and
   assign the same group. Document that only **direct** members get in once this
   is on, because the assignment doesn't follow nested groups while the claim does.
3. Validate the ID token as usual: signature, `iss` containing the tenant ID,
   `aud` equal to the client ID, `exp` and `nonce`
   ([ID token claims](https://learn.microsoft.com/en-us/entra/identity-platform/id-token-claims-reference)).
   Identify the user by `oid` and `tid`. Show `name` or `preferred_username` only
   for display, because Microsoft says `preferred_username` "can't be used to make
   authorization decisions".

## 4. What the operator configures

### In Entra (admin center, at least Cloud Application Administrator)

1. **App registrations → New registration**
   - Name: `postfix-relay-dashboard`
   - Supported account types: *Accounts in this organizational directory only*
   - Redirect URI: platform **Web**,
     `https://mailrelay.example.com:8443/auth/callback`. Use `POSTFIX_HOSTNAME`,
     the dashboard's port, and the callback path the implementation fixes.
2. **Certificates & secrets → New client secret**, with an expiry of 12 months or
   less. Note the **Value**.
3. **Token configuration → Add groups claim → Security groups.** Under *ID*, keep
   *Group ID*.
4. **API permissions:** keep only **Microsoft Graph → Delegated → `User.Read`**,
   which overage checks need, then **Grant admin consent**. Add **no**
   application permissions.
5. Note the **Application (client) ID**. The Directory (tenant) ID is the relay's.
6. **Groups → the dashboard group → Object ID:** note it.
7. *Optional, needs P1/P2:* **Enterprise applications → postfix-relay-dashboard →
   Properties → Assignment required = Yes**, then **Users and groups → Add
   user/group →** the dashboard group. Direct members only.

Whether a new registration already carries `User.Read` by default wasn't checked
against a primary source (**unconfirmed**). Step 4 makes the end state explicit
either way.

### In the repo (names are proposals: the map's *Configuration and secrets* settles them)

In `.env`. These aren't secret, and the relay may see them:

```bash
COMPOSE_PROFILES=dashboard              # like letsencrypt
DASHBOARD_PORT=8443
DASHBOARD_AUTH=entra                    # or htpasswd
DASHBOARD_ENTRA_CLIENT_ID=<application (client) id>
DASHBOARD_ENTRA_GROUP_ID=<group object id>
# TENANT_ID is reused from the relay's settings
```

**Not in `.env`:** the dashboard's client secret. The relay receives all of `.env`.
Following the `cloudflare.ini` pattern, keep it in its own file, for example
`dashboard-entra.secret` (`chmod 600`, gitignored), mounted read-only only into
the dashboard. The session-cookie key should be generated on first start and kept
in the dashboard's volume, so the operator never handles it.

## 5. Off-the-shelf components and image size

All flows here are OIDC authorization code flow with PKCE. Microsoft recommends
PKCE "for all application types, both public and confidential clients", and a
confidential web app also sends its secret or assertion at the token endpoint
([auth code flow](https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-auth-code-flow)).

### oauth2-proxy (reverse proxy in front of the dashboard)

- It has an `entra-id` provider. `allowed_groups` takes group **object IDs**. It
  handles overage by reading `/me/transitiveMemberOf`, which needs `scope="openid
  User.Read"`. Without that scope, a user with more than 200 groups signs in with
  zero groups. `entra_id_allowed_tenants` restricts tenants.
  [docs](https://oauth2-proxy.github.io/oauth2-proxy/configuration/providers/ms_entra_id),
  source [`providers/ms_entra_id.go`](https://github.com/oauth2-proxy/oauth2-proxy/blob/v7.15.6/providers/ms_entra_id.go)
  (reads `_claim_names`, pages `transitiveMemberOf`).
- PKCE: `--code-challenge-method=S256`. It also has `--htpasswd-file` ("additionally
  authenticate against a htpasswd file", bcrypt only), `--https-address`,
  `--tls-cert-file` and `--tls-key-file`. Every flag is also an `OAUTH2_PROXY_*`
  environment variable.
  [overview](https://oauth2-proxy.github.io/oauth2-proxy/configuration/overview)
- **It loads the TLS certificate once at start.** `getCertificate` is called from
  `setupTLSListener` and stored in `tls.Config.Certificates`, with no reload
  ([`pkg/proxyhttp/server.go` @ v7.15.6](https://github.com/oauth2-proxy/oauth2-proxy/blob/v7.15.6/pkg/proxyhttp/server.go)).
  Every certificate renewal would need a restart. The relay, by contrast, reloads
  its certificate within 5 minutes.
- Whether oauth2-proxy can run with **htpasswd only**, with no OIDC provider
  configured, is **unconfirmed**.
- Size, latest release v7.15.6 (2026-11-05), `quay.io/oauth2-proxy/oauth2-proxy`,
  linux/amd64: **21.2 MB compressed** (sum of layer sizes in the registry
  manifest) and **70.4 MB** by `docker image inspect` after a pull. It is a
  second container in front of the dashboard, with its own cookie secret.

### A library inside the dashboard (stack chosen in #13)

Measured on this host on 2026-12-04:

| Stack | Libraries | Added size |
|---|---|---|
| Go (static, `-ldflags="-s -w"`, go1.27.4) | `github.com/coreos/go-oidc/v3` v3.22.0 + `golang.org/x/oauth2` v0.38.0 (pulls `go-jose/v4`) | binary 6.33 MB → 7.84 MB: **about +1.5 MB** |
| Python 3.13 (`pip install --target`) | `msal` 1.39.0 (+ requests, PyJWT, cryptography) | **about 22 MB** installed |
| Python 3.13 | `Authlib` 1.9.11 + `requests` | **about 25 MB** installed |

For scale, `python:3.13-slim` is 176 MB and the relay image is 209 MB
(`docker image inspect` / `docker image ls` on this host). Most of the Python
weight is `cryptography`, which either Python library needs for signature checks.

- `x/oauth2` has PKCE helpers: `GenerateVerifier` and `S256ChallengeOption`. The
  measured program compiles and uses both.
- MSAL Python's `initiate_auth_code_flow` "provides PKCE protection automatically"
  ([`msal/oauth2cli/oauth2.py`](https://github.com/AzureAD/microsoft-authentication-library-for-python/blob/dev/msal/oauth2cli/oauth2.py)),
  and MSAL is Microsoft-supported.

### Recommendation

Do sign-in **inside the dashboard** with the stack's standard library: go-oidc +
x/oauth2 for Go, or MSAL for Python. It costs about 1.5 MB (Go) or about 22 MB
(Python). It reuses whatever certificate-reload logic the dashboard needs anyway,
and keeps one container. oauth2-proxy is a sound fallback if the chosen stack
lacks a maintained OIDC library. It costs about 21 MB compressed, a restart on
each certificate renewal, and a second cookie secret.

## Not confirmed

- Whether Entra accepts redirect URIs on single-label hosts or `.local` names.
  Recommend a fully qualified name and test it.
- Which Microsoft 365 plans include Entra ID P1, which group assignment needs.
- Whether a new registration includes delegated `User.Read` by default.
- Whether oauth2-proxy runs with htpasswd only and no OIDC provider.
- Whether go-oidc or x/oauth2 can sign client assertions, which a certificate
  credential needs.
- That a role-less app-only token from a leaked dashboard secret is refused by
  every Graph endpoint. This is inferred from the permission model and was not
  tested.
