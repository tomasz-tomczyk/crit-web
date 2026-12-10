# Crit Web — Development Guide

Hosted Phoenix LiveView app that receives shared reviews from the [Crit](https://github.com/tomasz-tomczyk/crit) local CLI and renders them at `/r/:token`. Same review surface as the local tool — see `../CLAUDE.md` for the parity contract.

## Project map

```
crit-web/
├── lib/
│   ├── crit/                        # Domain logic
│   │   ├── application.ex           # OTP app supervision tree
│   │   ├── repo.ex                  # Ecto repo
│   │   ├── schema.ex                # Base schema module
│   │   ├── review.ex                # Review schema (token, delete_token, last_activity_at, review_round, cli_args, repo_name)
│   │   ├── comment.ex               # Comment schema (review_id, parent_id, start_line, end_line, body, scope, resolved, author_identity, author_display_name, file_path, quote, external_id)
│   │   ├── review_round_snapshot.ex # Per-round snapshot of review files
│   │   ├── reviews.ex               # Context: create/get/delete reviews with comments (10 MB total limit)
│   │   ├── reviews/inactive_cleanup_worker.ex # Oban cron job: deletes reviews inactive for 30 days
│   │   ├── output.ex                # Formats review data for API responses
│   │   ├── display_name.ex          # Author display name logic (40-char max; "[bot]" suffix reserved for service accounts)
│   │   ├── integrations.ex          # Integration metadata (editors, AI tools)
│   │   ├── changelog.ex             # GenServer: fetches and caches GitHub releases
│   │   ├── rate_limit.ex            # Hammer-based rate limiting
│   │   ├── release.ex               # Release migration helpers
│   │   ├── config.ex                # Runtime config helpers
│   │   ├── statistics.ex / statistic.ex   # Usage statistics
│   │   ├── accounts.ex + accounts/scope.ex # Phoenix 1.8 scope-based auth
│   │   ├── organizations.ex               # Org context: create/manage orgs, memberships, invites
│   │   ├── organizations/                 # Organization, OrganizationMembership, OrganizationInvite schemas + OrgNotifier
│   │   ├── mailer.ex                      # Swoosh mailer (local in dev/test, SMTP in prod)
│   │   ├── user.ex / user_api_token.ex     # Authenticated user + CLI bearer tokens
│   │   ├── service_accounts.ex             # Org-owned agent accounts + `crit_sa_` tokens (create, verify, revoke, expiring_soon)
│   │   ├── service_account.ex / service_account_token.ex # Their schemas (token scopes, optional expiry, soft revoke)
│   │   ├── review_response.ex              # A verdict on one review round (commented/approved/changes_requested); drafts are comments with `pending`
│   │   ├── webhooks.ex / webhook_delivery.ex # Webhook secrets, enqueue/2 (outbox), signing, test event, redeliver, auto-disable, delivery log
│   │   ├── webhooks/ # url_guard.ex (SSRF guard), resolver.ex (+ inet/stub), deliver_worker.ex (Oban `webhooks` queue), cleanup_worker.ex (30-day cron)
│   │   ├── device_codes.ex / device_code.ex / device_codes/cleanup_worker.ex # OAuth device flow (Oban cron cleanup)
│   │   ├── sentry_filter.ex / sentry_http_client.ex # Sentry plumbing
│   ├── crit_web/
│   │   ├── router.ex                # Routes: marketing, /r/:token, /dashboard, /settings, /overview, /api/*, /api/device/*, /api/auth/*, /auth/cli/*
│   │   ├── endpoint.ex              # Phoenix endpoint
│   │   ├── user_auth.ex             # Auth plug + on_mount hooks; sets current_scope
│   │   ├── controllers/             # page, review, api, auth, oauth, health, device, device_api, auth_api
│   │   ├── bearer_auth.ex           # Resolves a Bearer token (user or `crit_sa_`) to a Scope for the API plugs
│   │   ├── live/
│   │   │   ├── review_live.ex       # LiveView for /r/:token
│   │   │   ├── review_live.html.heex # Review page template (uses crit-* CSS classes)
│   │   │   ├── dashboard_live.ex    # User dashboard
│   │   │   ├── reviews_live.ex      # /reviews — the user's reviews
│   │   │   ├── settings_live.ex     # User settings, including CLI token management
│   │   │   ├── themes_live.ex       # /themes — theme preview
│   │   │   ├── overview_live.ex     # Selfhost admin overview
│   │   │   ├── admin_users_live.ex / admin_settings_live.ex # /admin/* (selfhosted only)
│   │   │   └── org/                 # Org LiveViews (CritWeb.Org.*)
│   │   │       ├── select_live.ex   # /orgs — pick active org, view pending invites
│   │   │       ├── new_live.ex      # /orgs/new — create org
│   │   │       ├── overview_live.ex # /orgs/:org_slug
│   │   │       ├── reviews_live.ex  # /orgs/:org_slug/reviews
│   │   │       ├── members_live.ex  # /orgs/:org_slug/members — members, roles, invites (send/resend/revoke for admins)
│   │   │       ├── settings_live.ex # /orgs/:org_slug/settings — name/slug (admin)
│   │   │       ├── service_accounts_live.ex # /orgs/:org_slug/service-accounts[/:id] — service accounts, tokens, webhook (admin)
│   │   │       ├── service_account_access.ex # Token scopes <-> the page's Reviews/Comments choices and plain-English access sentences
│   │   │       └── invite_accept_live.ex # /invites/:token — accept/decline from email link
│   │   ├── components/              # core_components.ex, layouts.ex
│   │   └── plugs/                   # security_headers, rate_limit, api_auth, require_bearer_auth, require_token_scope, localhost_cors, canonical_host
│   └── mix/tasks/
│       └── crit.refresh_integrations.ex
├── assets/
│   ├── js/
│   │   ├── app.js                   # Phoenix JS setup + LiveView hooks
│   │   ├── document-renderer.js     # Port of crit local's rendering logic
│   │   ├── pierre-runtime.js        # Code renderer glue (vendored Pierre/Shiki)
│   │   └── code-file-view.js        # A code file as a Pierre File
│   ├── vendor/crit/                 # crit's renderer modules (scripts/sync-pierre.sh)
│   └── css/
│       └── app.css                  # Review page CSS (crit-* classes) + Tailwind
├── priv/repo/migrations/
├── priv/static/pierre/              # crit's Pierre/Shiki bundle (scripts/sync-pierre.sh)
├── config/                          # Dev/test/prod/runtime config
├── test/                            # ExUnit tests
└── .github/workflows/ci.yml         # CI: format, compile, sobelow, audit, test
```

## Key architecture

1. **Review page rendering** — the LiveView loads review data, then `document-renderer.js` (a Phoenix hook) renders it client-side: markdown with markdown-it + mermaid, code files with crit's `@pierre/diffs` build (Shiki in a worker pool), fenced code with Shiki too. Mirrors `crit` local's rendering. The Pierre bundle and crit's renderer modules are vendored verbatim (see the Pierre section below).
2. **API for CLI uploads** — `POST /api/reviews` accepts review files + comments + metadata from the CLI's Share button. `PUT /api/reviews/:token` upserts updates. A missing `comments` key keeps stored comments and, when file content changed, carries line comments onto the new text (anchor plus a drifted flag when that text is gone). An explicit list, including `[]`, replaces the published comments: a payload comment (or reply) that names a stored one by `web_id` (its crit-web id, which `crit fetch` keeps; this review's comments only) or else by `external_id` updates that row in place, keeping its id, author and `response_id`; the rest are deleted or inserted. Drafts are never in a payload and are kept. See `lib/crit_web/CLAUDE.md` § 4c. `review_round` in the body is ignored; the server bumps it when content changes. An optional `responses` list (the sharer's local responses) is upserted by `external_id` for the bearer user; a missing key keeps stored responses. Returns `{url, delete_token}`.
3. **Delete via token** — reviews are deleted by passing the `delete_token` (not auth). The CLI stores this in the review file.
4. **Rate limiting** — Hammer-based via `CritWeb.Plugs.RateLimit`, applied across browser + API pipelines.
5. **Auth + identity** — Phoenix 1.8 scope pattern: `Crit.Accounts.Scope` carries either an authenticated `user` (OAuth or selfhost password) or an anonymous `identity` (session-bound visitor ID), plus a `display_name`. `CritWeb.UserAuth` plug + `on_mount` hooks set `conn.assigns.current_scope` / `socket.assigns.current_scope`. `user` and `identity` are mutually exclusive — see `lib/crit_web/CLAUDE.md` for the full scope contract.
6. **CLI auth** — OAuth device flow (`/api/device/*`, `/auth/cli/*`) issues bearer tokens (`UserApiToken`) used by the CLI. `Plugs.RequireBearerAuth` gates `/api/auth/*`.
6a. **Service accounts** — org admins create service accounts for agents; their `crit_sa_` tokens carry scopes and an optional expiry. The API plugs resolve them to a service-account `Scope` (one org, never a user). A bad service token is always a 401. See `lib/crit_web/CLAUDE.md` § 4a.
6b. **Webhooks** — a service account may have one webhook URL. A response on a review it created (by anyone but itself) queues a `response.submitted` delivery inside the response transaction (`Crit.Webhooks.enqueue/2`); `Crit.Webhooks.DeliverWorker` signs and sends it through the SSRF guard (`Crit.Webhooks.URLGuard`), pinned to the checked IP. Format and retry rules: README "Service-account webhooks" and `/self-hosting#webhooks`. Tests resolve DNS through `Crit.Webhooks.Resolver.Stub` and send through `Req.Test` (`config/test.exs`).
7. **Comment threading** — comments support nested replies (`parent_id` self-referential FK) and `resolved` boolean. Comments have `scope` (`"line"` / `"file"` / `"review"`) and an optional `file_path` / `quote`. The review LiveView handles reply CRUD and resolve/unresolve.
8. **Limits**: HTTPS only, `noindex` meta on review/auth pages, **10 MB** total review payload (`@max_total_size` in `reviews.ex`), 50 KB per comment body (`51_200`), 40-char display name, 500-char file path, 64 CLI args x 256 bytes. Reviews expire after 30 days of inactivity (`last_activity_at`). Rate-limit write endpoints per IP.
9. **Stack**: Elixir 1.19.5 / OTP 28.1 / PostgreSQL 17 / Phoenix 1.8.5 / LiveView 1.1. Tailwind v4 (via `@import "tailwindcss" source(none);` in `app.css` — no `tailwind.config.js`). Bandit HTTP server.

<important if="you need to run, build, test, or pre-commit-check crit-web">

```bash
mise run up               # Install deps, setup DB, start server on :4000
mix test                  # Run all tests
mix test path/to/test.exs:42  # One test by line
mix precommit             # compile --warnings-as-errors, deps.unlock --unused, format, sobelow --skip, deps.audit, test
mise run e2e              # Run the full Playwright e2e suite (installs everything it needs first)
mise run e2e e2e/accessibility.spec.ts  # Run a single e2e spec (args pass through to `npx playwright test`)
mise run test:js          # Review page JS unit tests (assets/test/*.test.mjs, node --test)
```

Tests use `DataCase` (database) or `ConnCase` (HTTP). Test database: `crit_test`; the Playwright e2e server (`E2E=true`) uses `crit_e2e`, so e2e rows never leak into ExUnit runs. Local Postgres listens on **5433** (host) → 5432 (container); `DB_PORT` defaults to 5433 via `mise.toml` and `.envrc`, so `mise exec -- mix test` / `mise run test` just work (an explicit `DB_PORT` still overrides). Start the DB first with `mise run db:start` (idempotent). Always run `mix precommit` when done with a change.

**E2E** (Playwright): `mise run e2e` is the one command — idempotent and self-bootstrapping, so a fresh worktree runs the suite without any manual `npm install`. It runs `npm ci` (root Playwright deps, which `wt step copy-ignored` can't copy because the source checkout never installs them), `npx playwright install chromium`, `npm install --prefix assets`, `mix assets.build`, ensures the DB is up, then `npx playwright test`. `playwright.config.ts`'s managed `webServer` starts Phoenix and runs ecto.create/migrate itself. Mirrors `.github/workflows/e2e.yml`.

CI runs the same sequence in `.github/workflows/ci.yml` (Postgres 17 service, Elixir 1.19 / OTP 28), with `mix coveralls.json` instead of plain `mix test` for Codecov upload. `.github/workflows/coverage.yml` uploads the same coverage on push to `main`.
</important>

<important if="you need to know the route surface or are adding/modifying a route">

**Marketing / public (browser, indexable):**

- `/` — homepage
- `/features`, `/features/:slug` — feature pages
- `/integrations`, `/integrations/:tool` — integrations
- `/getting-started`, `/self-hosting`, `/changelog` — docs / release notes
- `/newsletter` — hosted-only published newsletter archive and email signup
- `/newsletter/:slug`, `/newsletter/:slug/images/:name` — hosted-only issue HTML and images
- `POST /newsletter/subscribe` — requests a confirmation email (no account required)
- `GET`/`POST /newsletter/confirm/:token`, `/newsletter/unsubscribe/:token` — hosted-only subscription actions; GET renders a confirmation form, POST changes consent (noindex)
- `/terms`, `/privacy` — legal
- `GET /health` — healthcheck (no pipeline)

**Auth (browser):**

- `GET /auth/login` — OAuth provider redirect
- `GET /auth/login/callback` — OAuth callback
- `POST /auth/login` — selfhost password login (legacy)
- `POST /auth/logout`, `DELETE /auth/logout`
- `POST /set-name` — set anonymous display name
- `/auth/cli`, `/auth/cli/authorize` (`GET`/`POST`), `/auth/cli/cancel`, `/auth/cli/success` — CLI OAuth device-flow browser pages (noindex)

**LiveViews (browser, noindex):**

- `/r/:token` — review surface (`live_session :review`)
- `/themes` — theme preview (`live_session :themes`)
- `/dashboard`, `/reviews`, `/settings` — `live_session :user`, requires authenticated user
- `/orgs`, `/orgs/new`, `/invites/:token` — `live_session :user`, requires authenticated user
- `/orgs/:org_slug`, `/orgs/:org_slug/reviews`, `/orgs/:org_slug/members` — `live_session :org`, requires authenticated user + org membership (slug in URL). Invites are managed on the members page.
- `/orgs/:org_slug/settings` — `live_session :org_admin`, requires authenticated user + org membership + admin role
- `/orgs/:org_slug/service-accounts`, `/orgs/:org_slug/service-accounts/:id` — `live_session :org_admin`; service accounts, their tokens (reveal once), webhook URL and secret, reviews and delivery log (`Org.ServiceAccountsLive`, linked from org settings)
- `/overview` — `live_session :admin`, selfhost admin only
- `/admin/users`, `/admin/settings` — `live_session :admin_panel`, selfhosted only, instance admin

**Browser controllers (noindex):**

- `GET /r/:token/raw/*file_path` — raw file content (text/plain, noindex)
- `GET /remote-image?src=&alt=` — click-to-load frame for one remote image (`crit-remote-images.js`), with its own sandboxed CSP

**API (`/api`, all noindex):**

Service-account tokens need a scope per action (in brackets); actions without one are refused to them. See `lib/crit_web/CLAUDE.md` § 4a.

- `POST /reviews` — create review (from CLI share) [`reviews:write`]
- `PUT /reviews/:token` — upsert review (bumps `review_round`) [`reviews:write`]. Needs `delete_token` and org access; a service account's review also needs that service account's token.
- `DELETE /reviews` — delete review (requires `delete_token`) [`reviews:delete`]. A service account's review also needs that service account's token.
- `OPTIONS /reviews` — CORS preflight
- `GET /reviews/:token/document` — review document content [`reviews:read`]
- `GET /reviews/:token/comments` — published review comments; `?include_drafts=1` adds the caller's own drafts (`pending: true`) [`comments:read`]
- `GET /export/:token/review` [`reviews:read` + `comments:read`], `GET /export/:token/comments` [`comments:read`] — export
- `GET /reviews/:token/responses` — the review's responses, oldest first, as a bare JSON array [`comments:read`]
- `POST /reviews/:token/responses` — submit a response `{state, body}` and publish the caller's drafts; signed-in users and service accounts only, the creator only `commented`. `commented` and `changes_requested` need a `body` or a draft to publish, else 422 `{"error": "nothing_to_send"}`; drafts are not published while the review's comment policy refuses the caller (403) [`comments:write`]
- `GET /reviews/:token/status` — polling summary for agents (`review_round`, `latest_response`, `responses_in_round`; each response has `is_review_owner` and `author_is_org_member`, see `lib/crit_web/CLAUDE.md` § 4b), ETag + 304, `Cache-Control: no-store`, 60/min per review and IP [`reviews:read`]
- `GET /share-policy` — instance share policy (no auth)

**Device-flow API (`/api/device`, no ApiAuth):**

- `POST /code`, `POST /token` — OAuth device-flow endpoints

**Bearer-auth API (`/api/auth`):**

- `GET /whoami` — `{type: "user", id, name, email}`, or `{type: "service_account", name, org: {name, slug}}` for a service token (no `id`: the CLI caches it as a user id)
- `GET /orgs` — list user's organizations (`[{name, slug, role}]`); a service account gets only its own org (`role: "service_account"`)
- `DELETE /token` — revoke current bearer token (403 for service tokens)
- `GET /api/reviews` (own `/api` scope, not under `/api/auth`) — list the caller's reviews, or an org's with `?org=<slug>`; cursor-paginated via `limit` (≤500) + `after`. A service account [`reviews:read`] lists only its org.

**Test/dev seeding (`/api/...`, compiled out of prod):** `seed-comment`, `seed-reply`, `seed-resolve`, `test/seed-user`, `test/seed-org`; `GET /test/login-as/:user_id` (browser session).

Service accounts, responses and webhooks (`CritWeb.SeedController` + `Crit.TestSeeds`, both compiled only in dev/test; `test/crit_web/seed_routes_compiled_out_test.exs` checks it). The Playwright suite and the crit CLI suite call them, so the shapes are a contract (`test/crit_web/controllers/seed_controller_test.exs`). Errors are `{error: "<reason>"}` with 404 (`not_found`, `org_not_found`, `user_not_found`) or 422 (`author_required`, `state_not_allowed`, `invalid_state`, `cannot_respond`, `invalid_expiry`, `validation_failed` + `details`).

- `POST /test/seed-org-member` `{org_slug, user_id, role?: "member"|"admin"}` → `{organization_id, org_slug, user_id, role}`
- `POST /test/seed-service-account` `{org_slug, service_account_id?, name?, scopes?: [..] (default all), expires?: days | "never" | ISO date/datetime (past allowed), token_name?, webhook_url?}` → `{service_account_id, name, display_name: "<name>[bot]", org_slug, token: "crit_sa_…", token_id, scopes, expires_at, webhook_url, webhook_secret: "whsec_…" | null}`. With `service_account_id`, issues another token for that account. `webhook_url` goes through the SSRF guard.
- `POST /test/seed-expire-token` `{token_id, expires_at?}` (default a minute ago) → `{token_id, expires_at}`; `POST /test/seed-revoke-token` `{token_id}` → `{token_id, revoked_at}`
- `POST /reviews/:token/seed-response` `{user_id | service_account_id, state?: "commented" (default) | "approved" | "changes_requested", body?, comments?: [{body, file?, start_line?, end_line?, scope?}], pending?: false, review_round?}` → `{response: <GET /responses entry> | null, comments: [<GET /comments entry>]}`. Writes `comments` as drafts, then submits the response (publishing them) unless `pending: true`. The normal rules apply (D4, D5, comment policy). `review_round` moves the response to another round afterwards.
- `POST /test/seed-run-webhook-jobs` → `{jobs}`: scheduled and retryable `webhooks` jobs become due now (skips the backoff)
- `POST /test/seed-webhook-failing-since` `{service_account_id, days_ago? | at?: ISO | null}` → `{service_account_id, webhook_failing_since}`
- `POST /test/seed-webhook-dns` `{host, lookups: [["ip", ..], ..]}`: stub resolver answers, one list per lookup, the last repeats
- `POST /test/seed-webhook-config` `{allow_private_hosts: bool}` → `{allow_private_hosts, previous}` (server-wide; restore it)
- `GET /test/webhook-deliveries?service_account_id=` → `{webhook_disabled_at, webhook_failing_since, deliveries: [{id, event, status, attempts, last_status_code, last_error, delivered_at, payload, inserted_at}]}` (newest first)
- `POST /test/seed-notifications` `{enabled: bool}` → `{enabled, previous}`; `GET /reviews/:token/test-notifications` → `[{id, recipient_user_id, status, comment_ids}]`

The e2e server (`playwright.config.ts`) starts with `WEBHOOK_ALLOW_PRIVATE_HOSTS=true` and `WEBHOOK_DNS_STUB="hook.test=127.0.0.1;rebind.test=93.184.216.34|169.254.169.254"`. The security server shares its database and sets `E2E_WEBHOOKS_QUEUE=false`, so deliveries run only on the main server.
</important>

<important if="you are modifying CSS in app.css or working on a page's styling">

**Review page** (`/r/:token`): Custom CSS only. All styles in `app.css` using `--crit-*` CSS variables and `.crit-*` / `.line-*` / `.comment-*` classes. No Tailwind utilities. Must match `crit` local's look.

**All other pages**: Tailwind utility classes in templates. No custom CSS classes in `app.css`.

Don't:
- Use Tailwind utilities on the review page
- Add component libraries for the review surface
- Add `.home-*` or `.legal-*` CSS classes to `app.css` — use Tailwind in templates
- Use `@apply` when writing raw CSS

Responsive & Touch rules for review page CSS:
- Mobile layout rules go inside `@media (max-width: 768px)`. Touch affordances go inside `@media (pointer: coarse)`. Desktop-only hover interactions go inside `@media (pointer: fine)`.
- Hover-only interactive elements (such as the markdown gutter's `.line-add`; code files use Pierre's own hover "+") must be `display: none` by default and `display: flex` inside `@media (pointer: fine)`. This prevents flash-on-tap on touch devices where `.drag-endpoint` briefly applies.
- Touch targets must be ≥ 44×44px under `@media (pointer: coarse)` (WCAG 2.5.5).
- Comment textarea and reply input must be `font-size: 16px` under mobile to suppress iOS Safari focus-zoom.

See `../CLAUDE.md` for the full parity contract between crit local and crit-web.
</important>

<important if="you are touching code highlighting, code files on the review page, theme palettes, or anything under priv/static/pierre or assets/vendor/crit">

## Code renderer and themes (vendored from crit)

crit renders code with `@pierre/diffs` (Shiki grammars and themes in a worker pool) and themes its whole review UI from the selected Shiki theme. crit-web uses crit's build, byte for byte:

- `priv/static/pierre/*.js.gz` — the bundle, worker, grammar/theme chunks and `palettes.js` (UI palette per theme). Served at `/pierre/<name>.js` by `CritWeb.Plugs.Precompressed` (gzip as-is, ETag; chunks cached for a year).
- `assets/vendor/crit/` — crit's `crit-code-highlight.js`, `crit-comment-templates.js`, `crit-pierre-adapter.js`, `crit-pierre-dom.js`, `crit-pierre-runtime.js`, `crit-selection-toolbar.js`, `crit-theme-boost.js` and `crit-palette.css`, plus the pluggable renderers (`crit-glob-match.js`, `crit-renderers.js`, `crit-renderer-mermaid.js`, `crit-diagram-overlay.js`: mermaid fences and `.mmd` / `.mermaid` files), bundled by esbuild. crit-web sets `window.mermaid` from its own `mermaid` npm chunk before rendering, so the renderer never loads crit's `mermaid.min.js`.

Never edit these by hand or `npm install @pierre/diffs` here. When crit changes them, run `scripts/sync-pierre.sh` and commit; `test/crit_web/pierre_sync_test.exs` fails on drift (and only checks presence when `../crit` is absent, e.g. CI).

crit-web's own glue:

- `assets/js/pierre-runtime.js` — loads the bundle (`/pierre/pierre-diffs.js`), the worker pool (absolute `/pierre/pierre-worker.js`), display options, fence highlighting, setting changes.
- `assets/js/code-file-view.js` — one Pierre `File` per code file (crit uses CodeView; crit-web's review list is not virtualized). Comments and open forms are line annotations.
- `assets/js/review-settings.js` — the `crit-settings` cookie (`lightPalette`, `darkPalette`, `boostContrast`, `codeOverflow`, `lineNumbers`, crit's key names). The System/Light/Dark theme stays in localStorage `phx:theme`.
- `CritWeb.ThemePalette` — reads `palettes.js.gz` at compile time and renders the chosen palette as CSS (`<style id="crit-palette">` in the root layout, `--crit-palette-*` for dark, light and system). `crit-palette.css` maps those onto `--crit-*`. No palette script runs before paint.
- `/themes` (`CritWeb.ThemesLive` + `assets/js/theme-preview.js`) — theme preview page linked from Settings.

File type follows crit: `.md` / `.markdown` / `.mdown` render as documents, everything else is a code file. Fenced code: `codeHighlight.prime()` before `buildLineBlocks`, lines emitted as `<code class="crit-code">`; comment bodies render plain and are highlighted once mounted (files mode only; preview mode keeps them plain, like crit live mode).
</important>

<important if="you are adding or modifying frontend JS in assets/js/">

- `document-renderer.js` uses markdown-it and mermaid — must stay version-aligned with `../crit/package.json`. See `../CLAUDE.md`. Syntax highlighting is not an npm dependency: it is crit's vendored Pierre/Shiki build (see "Code renderer and themes").
- Only `app.js` and `app.css` bundles are supported — import vendor deps, don't reference external scripts in layouts.
- **Never** write inline `<script>` tags in templates. Use colocated hooks (`:type={Phoenix.LiveView.ColocatedHook}`, name starts with `.`) or external hooks in `assets/js/`.
- **Never** attach listeners via `document.getElementById("x").addEventListener(...)` in `app.js` for elements rendered inside LiveView templates — they break across client-side patches (`<.link navigate={...}>`) because the new DOM node isn't the one you bound to. Use `JS` commands, a hook, or document-level event delegation.
</important>

<important if="you are making HTTP requests from Elixir code">

Use `:req` (`Req`) for HTTP requests. **Avoid** `:httpoison`, `:tesla`, `:httpc`.
</important>

<important if="you are writing or modifying LiveView templates (.heex) or HEEx fragments">

### Phoenix v1.8

- Begin LiveView templates with `<Layouts.app flash={@flash} ...>` — `Layouts` is already aliased in `crit_web.ex`
- Use `<.icon name="hero-x-mark" class="w-5 h-5"/>` for icons — never use `Heroicons` modules
- Use `<.input>` from `core_components.ex` for form inputs. Overriding `class=` replaces all default classes
- `<.flash_group>` lives in `layouts.ex` only — never call it elsewhere

### HEEx

- Use `~H` or `.html.heex` — never `~E`
- Use `to_form/2` + `<.form for={@form}>` + `<.input field={@form[:field]}>` — never pass changesets to templates
- Add unique DOM IDs to forms and key elements
- No `if/elsif` in Elixir — use `cond` or `case`
- Use `phx-no-curly-interpolation` on tags containing literal `{`/`}`
- Class lists must use `[...]` syntax: `class={["px-2", @flag && "py-5"]}`
- Use `{...}` for attribute interpolation, `<%= ... %>` for block constructs (`if`, `for`, `cond`) in tag bodies
- Use `<%!-- comment --%>` for HEEx comments
- Use `:for` comprehensions, not `Enum.each`
</important>

<important if="you are writing or modifying LiveView modules (Live*.ex) or LiveView hooks">

- Use `<.link navigate={href}>` / `<.link patch={href}>` — never `live_redirect` / `live_patch`
- Avoid LiveComponents unless specifically needed
- Name LiveViews with `Live` suffix (e.g. `CritWeb.ReviewLive`)

### Streams

- Use streams for collections — never assign raw lists
- Template: `phx-update="stream"` on parent, `:for={{id, item} <- @streams.name}` with `id={id}`
- Streams are not enumerable — to filter/refresh, refetch and `stream(..., reset: true)`
- Track counts via separate assigns, not stream length
- Never use deprecated `phx-update="append"` or `"prepend"`

### JS hooks

- `phx-hook="MyHook"` requires a unique `id` and `phx-update="ignore"` if the hook manages its own DOM
- Use `push_event/3` server→client, `this.pushEvent` client→server
- For UI toggles (popovers, dropdowns, mobile drawers, tabs), prefer `Phoenix.LiveView.JS` commands declaratively in the template — `JS.toggle_attribute({"hidden", "hidden"}, to: "#el")`, `JS.toggle_attribute({"aria-expanded", "true", "false"})`, `JS.toggle/1`. Pipe them together for multi-step toggles
- For click-outside-to-close, use `phx-click-away={JS.hide(to: "#id")}` on the inner content element. LiveView only fires the binding when the element is visible, so there's no race with the open click — no hook needed
- For behaviors `JS` still can't express (Escape close, focus traps, document-level dismiss for popovers anchored to a separate trigger), use a colocated hook scoped to the element. Hooks have lifecycle (`mounted`/`destroyed`) so listeners clean up on unmount

### LiveView tests

- Use `Phoenix.LiveViewTest` + `LazyHTML` for assertions
- Test with `element/2`, `has_element/2` — never match raw HTML
- Test outcomes, not implementation details
</important>

<important if="you are writing or modifying Ecto queries, schemas, changesets, or migrations">

- Preload associations in queries when accessed in templates
- `Ecto.Schema` uses `:string` type even for `:text` columns
- Use `Ecto.Changeset.get_field/2` to access changeset fields — don't use map access (`changeset[:field]`) on structs
- Don't list programmatic fields (e.g. `user_id`) in `cast` — set them explicitly
- Use `mix ecto.gen.migration` to generate migration files
</important>

<important if="you are writing or modifying any Elixir code in this project">

- Lists don't support index access (`mylist[i]`) — use `Enum.at/2`
- Block expressions (`if`, `case`, `cond`) must bind the result: `socket = if ... do ... end`
- Don't use `String.to_atom/1` on user input (memory leak)
- Use `start_supervised!/1` in tests, avoid `Process.sleep/1`
- Router `scope` blocks auto-prefix the module alias — don't add your own `alias`
- `Phoenix.View` is removed — don't use it
</important>

<important if="you are changing any agent-*.js or crit-agent.js in crit/">

The preview-agent scripts in `crit-web/priv/static/preview-agent/` are vendored **verbatim** from `crit/web/` — they are the exact set + order crit injects into preview iframes (`agentScriptFiles` in `crit/server.go`), plus `agent-marker.css` (served at `/agent-marker.css` locally). crit-web must serve byte-identical copies so DOM anchoring stays compatible across both renderers.

When you change any `agent-*.js`, `crit-agent.js`, or `agent-marker.css` in `crit/`:

1. Re-sync: run `crit-web/scripts/sync-preview-agent.sh` (copies the 8 files from `../crit/web/`).
2. Commit the re-synced files in **both** repos.

The drift-guard test `test/crit_web/preview_agent_sync_test.exs` fails loudly when the vendored copies diverge from `crit/web/` (and skips gracefully when the sibling `crit/` checkout is absent, e.g. CI). Do not edit `priv/static/preview-agent/*` by hand — always re-sync from crit.
</important>
