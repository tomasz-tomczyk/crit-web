# crit_web — Code-Local Conventions

Targeted rules for code under `lib/crit_web/`. The repo-level guide lives in `../../CLAUDE.md`; this file documents conventions specific to the web layer.

## SEO surface (sitemap + robots)

`/sitemap.xml` and `/robots.txt` are served dynamically by
`PageController` (`sitemap_xml/2`, `robots_txt/2`). The static
list of marketing URLs lives in the `@sitemap_paths` module
attribute on `PageController`.

**When you add, rename, or remove a public URL** (a new feature
page, integration page, marketing route), update `@sitemap_paths`
in the same change. URLs that aren't in the sitemap won't be
crawled, and stale entries cause 404s in Google Search Console.

`Disallow: /r/` is intentionally **not** in `robots.txt` — review
indexability is gated per-review by `<meta name="robots">` driven
from `Review.visibility` in `ReviewLive.mount/3`.

## Scope pattern

Auth and visitor identity flow through `Crit.Accounts.Scope` (Phoenix 1.8 scope pattern). Callers pass a single `%Scope{}` instead of raw `user_id` / `identity` / `display_name` triples.

### 1. Argument-order convention

`%Scope{}` is the **first** argument of every scope-aware function in `Crit.Reviews`.

```elixir
# Good
def create_comment(%Scope{} = scope, %Review{} = review, attrs, opts \\ [])
def create_reply(%Scope{} = scope, comment_id, attrs, review_id)
def resolve_comment(%Scope{} = scope, comment_id, resolved, review_id)
def list_user_reviews_with_counts(%Scope{user: %User{id: id}})
```

The body unpacks scope locally — never pass `scope.user.id` / `scope.identity` from the caller:

```elixir
def create_comment(%Scope{} = scope, %Review{id: review_id}, attrs, _opts) do
  user_id = Scope.user_id(scope)
  identity = scope.identity
  display_name = scope.display_name
  # ...
end
```

### 2. When a function takes scope vs. when it doesn't

| Takes scope (✅)                                        | Does not (❌)                                  |
| ------------------------------------------------------- | --------------------------------------------- |
| Attribution-bearing mutations (`create_comment/4`, `create_reply/4`) | Token-authed entry points (CLI device flow, share API) |
| Owner-checked mutations (`resolve_comment/4`, `update_review_name/3`) | Pure data transforms (`Output.format/1`, formatters) |
| Subject-driven reads (`list_user_reviews_with_counts/1`) | Internal/admin batch jobs (`delete_inactive`) |
| LiveView mounts/handlers that act on behalf of the visitor | Lookups by external token (`get_by_token/1`)  |

If the function depends on **who is acting**, it takes scope. If it acts on a token, an admin job, or pure data, it doesn't.

### 3. The display_name rule

Public review pages are share-URL-readable. Emails must never appear there.

`Scope` builds `display_name` from `User.name` or the literal `"User"` — never the email. The fallback lives inside `Scope` (private `display_name_for/1`); call sites just read `scope.display_name`.

```heex
<%!-- ✅ public review page --%>
<span class="crit-user-name">{@current_scope.display_name}</span>

<%!-- ❌ never on the review page --%>
<span>{@current_scope.user.name || @current_scope.user.email}</span>
```

Layouts and the settings page (which serve authenticated users their own info behind auth) may show `@current_scope.user.email`. The review page may not.

### 4. Mutual exclusion invariant

A scope is one of three kinds. Never mix them.

| Kind | Set fields | Built by |
|---|---|---|
| User | `user` (+ `organization`/`membership` after `put_organization/3`) | `for_user/1`, `for_session/1` |
| Anonymous visitor | `identity`, or nothing (API caller without a token) | `for_visitor/2`, `for_session/1` |
| Service account | `service_account`, its `organization`, `token_scopes` | `for_service_account/2` |

- `Scope.for_session/1` resolves `user_id` first; if a user is found, identity is dropped.
- `Scope.for_user/1` zeroes identity.
- `Scope.for_visitor/2` only sets identity.
- `Scope.for_service_account/2` sets no `user`, `identity` or `membership`, so `user_id/1` is nil and `org_admin?/1` is false. `display_name` is `"<name>[bot]"`.

Always construct scopes via these public constructors. Never `%Scope{user: ..., identity: ...}` directly — bypassing the constructors lets you build illegal states.

### 4a. Service-account scopes

A service account is an org-owned agent that calls the API with a `crit_sa_` token (`Crit.ServiceAccounts`). It is not a user and not an org member.

- **Only API pipelines resolve it.** `CritWeb.BearerAuth` (used by `Plugs.ApiAuth` and `Plugs.RequireBearerAuth`) turns the token into `conn.assigns.current_scope`. Browser routes (LiveViews, `RawController`) never see one. A bad service token (unknown, revoked, expired) is always a 401, on hosted too; only a bad *user* token falls back to anonymous on hosted. Read the header only through `BearerAuth.from_conn/1`: the scheme is case-insensitive, and more than one `Authorization` header, or a `crit_sa_` value under any scheme that fails to verify, is a 401 in every mode.
- **Token scopes are checked per action.** Every controller reachable from `/api` declares `plug CritWeb.Plugs.RequireTokenScope, action: ["reviews:read", ...]`. An action missing from that map is refused to service accounts (403, deny by default). Scopes: `reviews:read`, `reviews:write`, `reviews:delete`, `comments:read`, `comments:write`. Scopes only narrow service accounts; they never apply to users. Use `Scope.service_account?/1` and `Scope.has_scope?/2`, never read `token_scopes` directly. `reviews:write` covers the `comments` list in a share payload (`POST /reviews`, `PUT /reviews/:token`): a token without `comments:write` may still send comments there, by design, since they are part of the review it may write.
- **One org, always.** `Reviews.check_org_access/2` lets a service account reach only reviews of its own org (public reviews of other orgs and personal reviews are refused). `create_review` defaults to its org and refuses any other `org` slug. `list_reviews_page` lists only its org.
- **Attribution.** Every comment it writes, including comments in a share payload, gets its `service_account_id` and the name `"<name>[bot]"`; payload author names are ignored. A re-share keeps an existing comment's `service_account_id` (or `user_id`), see § 4c. Comment JSON, exports and the review page read `author_type` (`user` / `identity` / `service_account`) from `Comment.author_type/1`; the review page shows the name without `[bot]` plus an outlined `.crit-bot-label` (`bot`, read as "service account"; `assets/js/author-badge.js`), and review lists use `ReviewTable.bot_author/1` (the org table puts it in the author column). People can't pick a name ending in `[bot]` (`Crit.DisplayName.parse/1`, `User` changesets). Names people don't pick are stripped with `DisplayName.strip_bot_suffix/1` instead of rejected: an OAuth profile name or trusted-proxy email name on sign-up, and a user's or anonymous sharer's payload `author_display_name` (a bare `[bot]` becomes nil).
- **Ownership on top of scopes.** It may update or delete only reviews with its own `service_account_id`, and edit, delete or resolve only comments with its own `service_account_id`. The human "review owner can resolve any comment" rule does not apply to it.
- **delete_token is not enough for its reviews.** `Reviews.check_token_actor/2` runs after a `delete_token` match on upsert and delete: a review with `service_account_id` set needs that service account's bearer token.
- **Admin UI.** `Org.ServiceAccountsLive` (`:org_admin` live_session) manages them through `Crit.ServiceAccounts` with the admin's user scope; every function there checks `org_admin?` and that the row belongs to the scope's org. Plaintext tokens and webhook secrets live only in a reveal assign until dismissed: never in a stream, flash, log or broadcast. Webhook secrets are stored encrypted (`Crit.Webhooks.encrypt_secret/1`); webhook URLs are checked only by `Crit.Webhooks.validate_url/2` (the SSRF guard, `Crit.Webhooks.URLGuard`; `resolve: false` for form validation while typing). Deliveries run the guard again and connect to the checked IP.
- **Pattern-match the kind** when a function must behave differently: `%Scope{service_account: %ServiceAccount{}}` first, then the user/visitor clauses. Don't infer "anonymous" from `Scope.user_id(scope) == nil`: a service account also has no user id.

### 4b. Draft comments and responses

A **response** (`Crit.ReviewResponse`) is a verdict on one round, like a GitHub PR review: `commented`, `approved` or `changes_requested`. A **draft** is a comment with `pending = true`, visible only to its author until they submit a response.

- **Every comment read goes through `Reviews.visible_comments/2`** (published comments plus the scope's own drafts). `get_by_token/2` and `list_comments/2` apply it; without a scope they return published comments only. New readers (endpoints, exports, counts, broadcasts) must use these, never a bare `from c in Comment` for display. Single-row paths (reply, resolve) treat someone else's draft as not found. `GET /api/reviews/:token/comments` returns the caller's drafts only with `?include_drafts=1`: released CLIs don't know `pending` and would re-share a draft as a published comment.
- **Never broadcast a draft.** ReviewLive pushes `comment_added` / `comment_updated` / `comment_resolved` / `reply_added` for a draft to its author only. `noop_refresh` broadcasts `:comments_changed` and each page reloads its own reader's comments. `Reviews.submit_response/3` broadcasts `{:response_submitted, %{response, comments}}` with the comments it published.
- **Who responds:** `Reviews.can_respond?/1` (users and service accounts, D4); the review's creator may only send `commented` (`allowed_response_states/2`, D5). Only callers that can respond may write drafts. `submit_response` refuses `commented` / `changes_requested` with no body and no draft to publish (`:nothing_to_send`), checked in its transaction, and refuses to publish drafts once the comment policy shuts the caller out. Someone else's draft is not found for edit and delete too, admins included. The review page limits responses (Finish review and "Add single comment") to 10 a minute per reader and review.
- **Notifications:** drafts record none; submitting records all published comments in one `Notifications.record_activities/3` call, so each recipient gets one digest.
- **Share payloads:** drafts are never in them. An explicit `comments` list keeps drafts (and the replies under them) and carries them forward. A `responses` list is imported for the bearer user only (origin `local`), upserted on `[review_id, external_id]`.
- **`author_is_org_member`** (boolean, never null) is on every response entry of `GET /api/reviews/:token/status` (`latest_response`, `responses_in_round`) and `GET`/`POST /api/reviews/:token/responses`, so an agent can tell its own team's verdict from an outsider's. On an org review it is true when the author is a member of the review's org at read time (someone who left reads false), or a service account of that org (a service account counts as a member of its own org). On a review without an org it is true only when the author is the review's owner (its user or service account), the same as `is_review_owner`. Computed by `Reviews.serialize_responses_for_api/2` / `review_status/1` with one membership query per request; `Reviews.author_is_org_member?/2` answers it for one response.
- **Webhooks:** `submit_response` and `add_single_comment` call `Crit.Webhooks.enqueue/2` inside their transaction (outbox). It sends `response.submitted` to the webhook of the service account that created the review, never for that account's own responses, and nothing for reviews created by people. Its `response` carries `author_is_org_member` (same rule as above, via `Reviews.author_is_org_member?/2`).

### 4c. Re-share with an explicit `comments` list

`PUT /api/reviews/:token` with `comments` runs `Reviews.replace_comments/4`. The CLI sends web-written comments it fetched as `{external_id: "web-N", web_id: <crit-web id>, user_id, body, ...}`; it never writes the web id into `external_id`.

- **Matching.** A payload comment names a stored top-level comment by `web_id` first, then by `external_id`. `web_id` counts only for a comment of this review; any other value names nothing. Each stored row is named at most once (first entry wins; a duplicate is inserted as new). A reply matches the same way, but only among the stored replies of the comment its parent named.
- **A match is updated in place.** It keeps its id, `user_id`, `service_account_id`, `author_identity`, display name and `response_id`; the payload never sets or changes these. Lines, file, anchor, quote and `resolved` come from the payload. The body comes from the payload only when the caller wrote the comment (same user, same service account, or an unverified `"imported"` / same-visitor comment); someone else's words stay. A matched reply keeps its author, and takes the payload body only if the caller wrote it.
- **No match.** Stored rows no payload entry names are deleted; payload entries that name nothing are inserted with bearer-token attribution (§ 4a and `resolve_attribution`). An old CLI without `web_id` therefore still replaces a web comment with a new imported row, but it can't take over a comment it names by `external_id`. A reply inserted under a new parent whose `external_id` equals a stored reply's keeps that reply's author, and its body too unless the caller wrote it.
- **Drafts** (`pending`) and replies under them are never in a payload, so they are never matched, changed or deleted by a re-share.
- **Service accounts** never change what they didn't write: a payload entry naming such a comment (by `web_id`, `external_id` or `id`) leaves it as it is, and only the service account's own replies under it come from the payload.

### 5. Authorising a mutation: `resolve_comment` as the worked example

A gated mutation looks up the row, then matches scope against the row's owner fields:

```elixir
defp check_resolve_permission(%Scope{} = scope, comment_id, review_id) do
  case Repo.one(query_for(comment_id, review_id)) do
    nil -> {:error, :not_found}
    %{parent_id: parent} when parent != nil -> {:error, :not_found}
    %{comment_user_id: cuid, comment_identity: cident, review_user_id: ruid} ->
      scope_uid = Scope.user_id(scope)

      cond do
        scope_uid != nil and scope_uid == ruid -> :ok            # review owner
        scope_uid != nil and scope_uid == cuid -> :ok            # comment author (auth)
        cuid == nil and scope.identity != nil and scope.identity == cident -> :ok  # comment author (anon)
        true -> {:error, :unauthorized}
      end
  end
end
```

New gated mutations follow the same shape: query the row, match the scope, return `{:error, :unauthorized}` on miss. The caller pattern-matches on `{:error, :unauthorized}` and renders 403.

### 6. Migration path for new code

Decision tree for a new context function:

> Does it depend on who is acting (auth or anon identity)? → scope-first.
> Otherwise → leave the signature alone.

```elixir
# New scope-aware function
def archive_review(%Scope{} = scope, review_id) do
  with :ok <- check_owner(scope, review_id) do
    # ...
  end
end

# Token-authed, no scope
def get_by_token(token), do: Repo.get_by(Review, token: token) |> Repo.preload(...)
```

In LiveViews and controllers, get scope from `socket.assigns.current_scope` or `conn.assigns.current_scope` — set by `CritWeb.UserAuth` plug / `on_mount` hook. Don't construct scopes ad-hoc in handlers.

### 7. Don't reintroduce

- `assign(:current_user, ...)` in LiveView — use `:current_scope` (the user-auth on_mount sets it).
- `get_session(conn, "identity")` outside `CritWeb.UserAuth` — read `conn.assigns.current_scope.identity`.
- `user.name || user.email` in any template served by the public review surface.
- Raw `Reviews.<func>(id, body, identity, display_name, ...)` threading — pass `scope` instead.
- Direct `%Scope{user: ..., identity: ...}` construction — use `for_user/1`, `for_session/1`, `for_visitor/2`.
- `Crit.Repo.*` calls in LiveViews or controllers — always go through a context function.
- `raise "not authorized"` in context functions — return `{:error, :unauthorized}` instead.
- `throw/catch` for access control in `mount/3` — use an `on_mount` hook in the router.
- `GET` routes that write to session — session-mutating endpoints must be `POST`-only (CSRF risk).
- `redirect` for same-app LiveView navigation — use `push_navigate` unless the destination is a controller action that writes session.

## Organizations & multi-tenancy

These patterns apply anywhere code is org-scoped (i.e., depends on `scope.organization`).

### Authorization in context functions

Every function that requires org-admin access uses a private `check_org_admin/1` and returns `{:error, :unauthorized}` — never `raise`:

```elixir
defp check_org_admin(scope) do
  if Scope.org_admin?(scope), do: :ok, else: {:error, :unauthorized}
end

def update_something(%Scope{} = scope, resource, attrs) do
  with :ok <- check_org_admin(scope),
       :ok <- check_belongs_to_org(scope, resource) do
    # ...
  end
end
```

### Cross-tenant guard

Every context function that accepts a resource by id must verify `resource.organization_id == Scope.org_id(scope)` before acting. Skipping this lets an admin of org A manipulate resources belonging to org B.

```elixir
defp check_belongs_to_org(scope, resource) do
  if resource.organization_id == Scope.org_id(scope), do: :ok, else: {:error, :unauthorized}
end
```

### Scope helpers

Use these helpers — never pattern-match on `scope.membership.role` or `scope.organization` directly:

| Helper | Returns |
|--------|---------|
| `Scope.org_admin?(scope)` | `true` when membership role is `"admin"` |
| `Scope.in_org?(scope)` | `true` when `scope.organization` is set |
| `Scope.org_id(scope)` | org id string or `nil` |

### Access control via `on_mount`, not `mount`

Use dedicated `on_mount` hooks for route-level guards. Don't `throw/catch` inside `mount/3`.

```elixir
# In user_auth.ex — define once
def on_mount(:require_org_admin, _params, _session, socket) do
  if Crit.Accounts.Scope.org_admin?(socket.assigns.current_scope) do
    {:cont, socket}
  else
    slug = socket.assigns.current_scope.organization.slug
    {:halt, socket |> put_flash(:error, "Admin access required.") |> redirect(to: "/orgs/#{slug}/members")}
  end
end

# In router.ex — compose on_mounts
live_session :org_admin,
  on_mount: [
    {CritWeb.UserAuth, :require_authenticated_user},
    {CritWeb.UserAuth, :ensure_org},
    {CritWeb.UserAuth, :require_org_admin}
  ], ... do
  live "/orgs/:org_slug/invites", OrgInvitesLive, :index
end
```

### Review visibility matrix

Reviews may optionally belong to an organization (`organization_id`). Visibility controls who can access:

| `organization_id` | `visibility` | Shown in org views | Who can access |
|---|---|---|---|
| set | `:organization` | yes | org members only |
| set | `:unlisted` | no | org members only (direct link) |
| set | `:public` | yes | anyone |
| nil | `:unlisted` | N/A | anyone with the link |
| nil | `:public` | N/A | anyone |
| nil | `:organization` | N/A | **nobody** (orphaned — org was deleted) |

The `organization_id` acts as an access boundary. When set, both `:organization` and `:unlisted` require org membership. The difference is discoverability (whether it appears in org review listings).

**Orphaned reviews**: when an org is deleted, `on_delete: :nilify_all` sets `organization_id` to nil but `visibility` stays `:organization`. These become inaccessible — `Reviews.check_org_access/2` rejects them.

### Review org access checks — all paths

Org membership for reviews must be checked on **every access path**, not just the LiveView mount:

| Path | Where the check lives |
|---|---|
| LiveView `/r/:token` | `ReviewLive.mount_review/4` via `Reviews.check_org_access/2` |
| Unauthenticated gate | `UserAuth.check_org_visibility_gate/1` (redirects to login) |
| API `GET /api/reviews/:token/*` | `ApiController` — `Reviews.check_org_access/2` in each action |
| API `PUT /api/reviews/:token` | `ApiController.update/2` — `Reviews.check_org_access/2` after the `delete_token` match |
| Raw `GET /r/:token/raw/*` | `RawController.show/2` — `Reviews.check_org_access/2` |

When adding a new endpoint that reads review content by token, it **must** call `Reviews.check_org_access(review, scope)` before returning data.

### Review lifecycle on user deletion

When a user deletes their account:
- **Personal reviews** (no `organization_id`): cascade-deleted with the user.
- **Org-scoped reviews**: `user_id` is nilified before deletion so the review survives under the org. The org retains the content; authorship attribution is lost.

This is handled in `Accounts.delete_user/1`. Don't change the `ON DELETE CASCADE` FK — the nilification happens in application code before the delete.

### Session writes must be POST-only

Any route that calls `put_session` must be `POST` (or `DELETE`). A `GET` route that writes session is CSRF-exploitable via `<img src>` or a plain link. Templates that trigger session-writing actions use `<.form method="post">` with CSRF token, not plain `<.link href>`.

### `push_navigate` vs `redirect` in LiveView handlers

| Destination | Use |
|---|---|
| Another LiveView route | `push_navigate(socket, to: ~p"/...")` |
| Controller action that writes session | `redirect(socket, to: ~p"/...")` |

`redirect` does a full-page reload; `push_navigate` keeps the LiveView socket alive.
