# Crit Web

[![CI](https://github.com/tomasz-tomczyk/crit-web/actions/workflows/ci.yml/badge.svg)](https://github.com/tomasz-tomczyk/crit-web/actions/workflows/ci.yml)
[![codecov](https://codecov.io/gh/tomasz-tomczyk/crit-web/graph/badge.svg)](https://codecov.io/gh/tomasz-tomczyk/crit-web)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Docker](https://img.shields.io/badge/ghcr.io-crit--web-blue)](https://ghcr.io/tomasz-tomczyk/crit-web)

The hosted share target for [Crit](https://github.com/tomasz-tomczyk/crit) - a local-first CLI for reviewing AI agent output with inline comments.

When you click **Share** in the crit CLI, your review (document + comments) is uploaded here and a public link is generated. Recipients see the full review page with inline comments, keyboard navigation, and theme switching - no install required.

**Hosted version:** [crit.md](https://crit.md)

This README is for people who want to run their own instance or work on crit-web. If you just want to use Crit, start at [crit.md/getting-started](https://crit.md/getting-started).

## How it works

1. You run `crit` locally to review files and add inline comments
2. Click **Share** - the CLI uploads the review to crit-web
3. Share the link - recipients see the full review with comments, no install required
4. **Unpublish** from the CLI when done

Reviews auto-expire after 30 days of inactivity.

## Newsletter

On crit.md, visitors can subscribe from the homepage, footer, or [newsletter archive](https://crit.md/newsletter) without creating an account. Public signups require email confirmation; signed-in dashboard and settings toggles apply immediately. Consent events record the signup source and page, confirmation, and unsubscribe history. Confirmation emails use the configured `SMTP_FROM` address. Set `TURNSTILE_SITE_KEY` and `TURNSTILE_SECRET_KEY` to check signups with Cloudflare Turnstile; the widget stays hidden unless Cloudflare wants the visitor to click a checkbox.

## Service accounts

A service account lets an agent or a CI job use the API without a person's
login. It belongs to an organization, and its comments show a `bot` label.

- An org admin creates one in the organization's settings, then creates a
  token for it. Tokens start with `crit_sa_` and are shown once. Send one as
  `Authorization: Bearer crit_sa_...`.
- Each token has scopes: `reviews:read` reads reviews, `reviews:write` shares
  and updates them, `reviews:delete` deletes them, `comments:read` reads
  comments and `comments:write` writes them. A call without the scope it
  needs gets a 403. A share or update with `reviews:write` may carry comments
  in its payload without `comments:write`: those comments are part of the
  review the token is allowed to write.
- A token reaches only its own organization's reviews, and changes only the
  reviews and comments its service account wrote.
- Tokens expire after 90 days unless you pick another date or "never".
  Revoke a token on the same page. A revoked or expired token gets a 401.
- A service account can have a webhook that tells it when someone responds to
  its reviews. See [Service-account webhooks](#service-account-webhooks).

## Responses and Finish review

A signed-in reader can finish a review with a verdict, like a pull request
review: **Comment**, **Approve** or **Request changes**. The person who
shared the review can only comment.

- Comments written while a response is in progress are drafts: only their
  author sees them. Finish review publishes them together with the verdict
  and an optional summary.
- Comment and Request changes need a summary or at least one draft.
  Approve needs neither.
- Agents can submit with `POST /api/reviews/:token/responses` and poll
  `GET /api/reviews/:token/status` to learn when someone responded.

## Self-Hosting

Crit Web can be self-hosted with Docker. You need PostgreSQL 17+.

### Option 1: `docker run` (you already have PostgreSQL)

```bash
docker run -d \
  -e DATABASE_URL=ecto://user:pass@your-db-host/crit_prod \
  -e SECRET_KEY_BASE=$(openssl rand -base64 64 | tr -d '\n') \
  -e SELFHOSTED=true \
  -e PHX_HOST=localhost \
  -e PHX_SERVER=true \
  -p 4000:4000 \
  ghcr.io/tomasz-tomczyk/crit-web:latest
```

Migrations run automatically on startup.

### Option 2: Docker Compose (includes PostgreSQL)

```bash
cp contrib/docker-compose.example.yml docker-compose.yml
cp .env.example .env
# Edit .env - at minimum, set SECRET_KEY_BASE:
#   openssl rand -base64 64 | tr -d '\n'
docker compose up -d
```

Visit `http://localhost:4000`.

### Connecting the crit CLI

Point the CLI at your instance:

```bash
# Per-command
crit --share-url https://reviews.yourdomain.com path/to/files

# Or set permanently
export CRIT_SHARE_URL=https://reviews.yourdomain.com
```

### Environment variables

| Variable | Required | Default | Description |
|----------|----------|---------|-------------|
| `DATABASE_URL` | Yes* | - | PostgreSQL connection URL (`ecto://USER:PASS@HOST/DB`) |
| `DB_HOST` | Yes* | - | Database host - use instead of `DATABASE_URL` |
| `DB_USER` | Yes* | - | Database user |
| `DB_PASSWORD` | Yes* | - | Database password |
| `DB_NAME` | Yes* | - | Database name |
| `DB_PORT` | No | `5432` | Database port (only used with `DB_HOST`) |
| `DB_SSL` | No | - | Set to `true` to enable SSL. Without `DB_SSL_CA_CERT`, connects encrypted without certificate verification (typical for AWS RDS) |
| `DB_SSL_CA_CERT` | No | - | Path to a CA certificate file. When set alongside `DB_SSL=true`, enables full `verify_peer` verification (requires volume mount in Docker) |
| `SECRET_KEY_BASE` | Yes | - | Session signing key. Generate with `openssl rand -base64 64` |
| `SELFHOSTED` | Yes | - | Set to `true` to enable self-hosted mode (dashboard, no marketing pages) |
| `WEBHOOK_ENCRYPTION_KEY` | No | derived from `SECRET_KEY_BASE` | Key that encrypts service-account webhook secrets at rest. If you change it (or `SECRET_KEY_BASE` while this is unset), rotate each webhook secret in the org's service-account settings |
| `LOCAL_REGISTRATION_ENABLED` | No | `true` | Set to `false` to close `/users/register` after creating the accounts you trust |
| `SMTP_HOST` | No† | - | SMTP relay hostname. Required with `SMTP_FROM` when discussion notifications are enabled; when unset, outgoing mail stays in the local Swoosh adapter |
| `SMTP_PORT` | No | `587` | SMTP port. `465` uses implicit TLS; other ports use STARTTLS |
| `SMTP_USERNAME` | No | - | SMTP auth username |
| `SMTP_PASSWORD` | No | - | SMTP auth password |
| `SMTP_FROM` | No† | - | From address for outgoing email (e.g. `noreply@yourdomain.com`). Required when `SMTP_HOST` is set or discussion notifications are enabled |
| `GITHUB_CLIENT_ID` | No | - | GitHub OAuth App client ID. Set with `GITHUB_CLIENT_SECRET` to enable GitHub login. When set, OAuth is required to access the dashboard and view reviews |
| `GITHUB_CLIENT_SECRET` | No | - | GitHub OAuth App client secret |
| `OAUTH_CLIENT_ID` | No | - | Generic OIDC/OAuth2 client ID for Google, GitLab, Okta, etc. Use with `OAUTH_CLIENT_SECRET` and `OAUTH_BASE_URL`. Mutually exclusive with `GITHUB_CLIENT_ID` |
| `OAUTH_CLIENT_SECRET` | No | - | Generic OAuth2 client secret |
| `OAUTH_BASE_URL` | No | - | OIDC discovery base URL, e.g. `https://accounts.google.com` |
| `PHX_HOST` | No | `localhost` | Hostname for URL generation |
| `PREVIEW_HOST` | No | - | Dedicated host for preview-mode iframes (e.g. `preview.example.com`). See [Preview mode isolation](#preview-mode-isolation) |
| `PORT` | No | `4000` | HTTP listening port |
| `FORCE_SSL` | No | `false` | Set `true` if terminating TLS at the app (not behind a reverse proxy) |
| `PHX_SCHEME` | No | `https` | URL scheme for link generation |
| `PHX_URL_PORT` | No | `443`/`80` | Port for generated URLs |
| `SENTRY_DSN` | No | - | Backend [Sentry](https://sentry.io) DSN. When unset, no Sentry traffic is generated. Self-hosted deployments leave this blank by default |
| `SENTRY_FRONTEND_DSN` | No | - | Browser SDK DSN. The `@sentry/browser` chunk is only fetched when this is set, so unset means zero third-party requests |
| `SENTRY_ENV` | No | `prod` (frontend) / `Mix.env()` (backend) | Sentry environment tag |
| `POOL_SIZE` | No | `20` | Database connection pool size. Keep it above 16, the background job limit |
| `WEBHOOK_ALLOW_PRIVATE_HOSTS` | No | `false` | Let service-account webhooks reach private, loopback and link-local addresses (and use `http`). Cloud metadata addresses stay blocked |
| `SENTRY_RELEASE` | No | `mix.exs` version | Release tag for Sentry events. The hosted Fly deploy auto-sets this to the commit SHA |

\* Set either `DATABASE_URL` **or** all four of `DB_HOST`, `DB_USER`, `DB_PASSWORD`, `DB_NAME`.

† Set `SMTP_HOST` and `SMTP_FROM` together, and only when you want discussion notifications.

### Discussion notification email

Review discussion digests are disabled by default. Configure `SMTP_HOST` and
`SMTP_FROM` (plus credentials when required), then enable notifications in
**Admin → Settings**. The same page controls the quiet window, maximum batching
delay, and terminal-record retention. Users can opt out under **Settings →
Reviews** when notifications are enabled for the instance. Set retention to
`0` to keep terminal notification records indefinitely.

Digests and organization invitations share `Crit.Mailer`. With no SMTP host,
mail uses the local Swoosh adapter. Delivery is durable and at-least-once: an
uncommon crash after SMTP accepts a message but before Crit records success can
result in a duplicate email.

### Behind a reverse proxy

The app listens on HTTP. Your reverse proxy (nginx, Caddy, Traefik) handles TLS.

```env
PHX_HOST=reviews.yourdomain.com
PHX_SCHEME=https
PHX_URL_PORT=443
```

### Preview mode isolation

Preview reviews embed user-authored HTML, CSS, and JavaScript in an iframe so you can click around a live page while commenting. By default that iframe loads from the same origin as the review page (`PHX_HOST`). User scripts in a shared preview could then read your session cookies and act as you on the main app.

Set `PREVIEW_HOST` to a separate hostname that points at the same crit-web container (via your reverse proxy). Preview raw assets are redirected there; the preview host only serves preview routes (`/r/.../raw/...`, agent scripts, health). Your login session stays on `PHX_HOST` and is not sent to the preview origin.

Recommended for any self-hosted instance where untrusted people can open shared preview links. Leave unset for local dev - the iframe loads root-relative and works on a single host.

```env
PHX_HOST=reviews.yourdomain.com
PREVIEW_HOST=preview.yourdomain.com
PHX_SCHEME=https
PHX_URL_PORT=443
```

Both hostnames must resolve to crit-web. Example Caddy snippet:

```caddy
reviews.yourdomain.com, preview.yourdomain.com {
    reverse_proxy localhost:4000
}
```

### Updating

```bash
docker compose pull
docker compose up -d
```

## Service-account webhooks

An org admin can give a service account a webhook URL. When someone else
submits a response on a review that account created, crit sends a signed
`POST`. The account's own responses are not sent to it. "Send test event"
sends a `ping`.

Headers:

- `X-Crit-Event`: `response.submitted` or `ping`
- `X-Crit-Delivery`: the delivery id; retries and redeliveries keep it
- `X-Crit-Timestamp`: Unix seconds when this attempt was signed
- `X-Crit-Signature-256`: `sha256=` + hex HMAC-SHA256 of `<timestamp>.<body>`,
  keyed with the whole secret (including `whsec_`)

Body of `response.submitted`:

```json
{
  "event": "response.submitted",
  "delivery_id": "6e987bc7-06ce-4fb1-abca-881cd02222a5",
  "occurred_at": "2026-12-10T14:54:19Z",
  "review": {"token": "KQ2MWBY2S775yOwOxgxME", "url": "https://crit.example.com/r/KQ2MWBY2S775yOwOxgxME", "review_round": 2},
  "response": {
    "id": "9c5ee2b8-7dc8-4235-9b35-2a88114d0535",
    "state": "changes_requested",
    "author": "Ana",
    "author_type": "user",
    "author_is_org_member": true,
    "comments_url": "https://crit.example.com/api/reviews/KQ2MWBY2S775yOwOxgxME/comments"
  }
}
```

`author_is_org_member` is true when the author was a member of the review's
organization when the response was submitted, or is a service account of that
organization. It is fixed when the event is queued: retries and redeliveries
send the same value. It is never null. Use it to tell your own team's verdict from
an outsider's on a public review.

`ping` has `event`, `delivery_id`, `occurred_at` and `service_account.name`.

Verify the raw body bytes and refuse old timestamps:

```python
import hashlib, hmac, time

def verify(secret: str, headers, body: bytes) -> bool:
    timestamp = headers["X-Crit-Timestamp"]
    if abs(time.time() - int(timestamp)) > 300:
        return False
    mac = hmac.new(secret.encode(), timestamp.encode() + b"." + body, hashlib.sha256)
    return hmac.compare_digest("sha256=" + mac.hexdigest(), headers["X-Crit-Signature-256"])
```

Answer 2xx within 10 seconds. Redirects are not followed. 408, 429, 5xx and
network errors are retried (8 attempts over about a day); other 4xx stop the
delivery. Deliveries can repeat and arrive out of order: dedupe by
`X-Crit-Delivery`, order by `review.review_round` and `occurred_at`, or poll
`GET /api/reviews/:token/status`. After 3 days of failures with no success the
webhook is turned off until its URL is saved again; a failure more than a day
after the previous one starts the count again. While it is off, only test
events are sent.

The URL must be `https` (`http` is also allowed self-hosted) and resolve only
to public addresses; crit checks on save and before each delivery and connects
to the address it checked. `WEBHOOK_ALLOW_PRIVATE_HOSTS=true` allows private,
loopback and link-local targets (cloud metadata addresses stay blocked).

## Development

```bash
mix setup       # Install deps, create DB, run migrations, build assets
mix phx.server  # Start dev server on :4000
mix test        # Run tests
mix precommit   # Full CI check before submitting
```

See [CONTRIBUTING.md](CONTRIBUTING.md) for more details.

## Privacy

Self-hosted Crit Web collects no analytics or tracking data. The public crit.md deployment uses [Umami](https://umami.is) for cookieless, aggregate website analytics (page views and traffic sources only - not linked to individual users or review content). See the [privacy policy](https://crit.md/privacy) for details.

## Getting help

- Bug in the hosted site or in self-hosting: [open an issue](https://github.com/tomasz-tomczyk/crit-web/issues).
- Bug in the `crit` CLI or in an agent integration: [open an issue on crit](https://github.com/tomasz-tomczyk/crit/issues).
- Security problem: see [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE)
