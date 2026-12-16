import { type Page, type APIRequestContext, type Locator, expect } from "@playwright/test";

// 127.0.0.1, not "localhost": macOS resolves localhost to IPv6 ::1 first, but
// the Phoenix/Bandit test server binds IPv4 only, so API calls to localhost get
// ECONNREFUSED. 127.0.0.1 works on macOS and CI (Linux) alike.
export const BASE_URL = `http://127.0.0.1:${process.env.CRIT_WEB_TEST_PORT || "4003"}`;

/**
 * Create a review via the API and return { token, url, deleteToken }.
 */
export async function createReview(
  request: APIRequestContext,
  opts: {
    files?: Array<{ path: string; content: string; status?: string; lang?: string; file_type?: string }>;
    comments?: Array<{
      start_line: number;
      end_line: number;
      body: string;
      file?: string;
      author_identity?: string;
      quote?: string;
      anchor?: string;
      external_id?: string;
    }>;
    reviewRound?: number;
    repoName?: string;
  } = {}
) {
  const files = opts.files ?? [
    {
      path: "example.md",
      content: "# Hello World\n\nThis is line 1\nThis is line 2\nThis is line 3\n",
    },
  ];

  const body: Record<string, unknown> = {
    files,
    review_round: opts.reviewRound ?? 0,
  };

  if (opts.comments) {
    body.comments = opts.comments;
  }
  if (opts.repoName) body.repo_name = opts.repoName;

  const res = await request.post(`${BASE_URL}/api/reviews`, { data: body });
  expect(res.status()).toBe(201);
  const data = await res.json();
  const token = (data.url as string).split("/r/")[1];
  return { token, url: data.url as string, deleteToken: data.delete_token as string };
}

/**
 * A small, self-contained preview page (HTML + CSS + JS) used by the preview
 * E2E spec. The HTML links style.css + app.js and exposes stable, easy-to-target
 * elements (a hero heading and a counter button) so the in-iframe Pin flow has
 * deterministic things to click. JS runs a trivial counter to prove scripts
 * execute inside the iframe.
 */
export const PREVIEW_HTML = `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <title>Preview Demo</title>
  <link rel="stylesheet" href="style.css" />
</head>
<body>
  <main class="card">
    <h1 id="hero">Preview Demo Heading</h1>
    <p class="tagline">A shared static preview.</p>
    <button id="counter" type="button">Clicked 0 times</button>
  </main>
  <script src="app.js"></script>
</body>
</html>
`;

export const PREVIEW_CSS = `body { font-family: system-ui, sans-serif; margin: 0; }
.card { max-width: 480px; margin: 3rem auto; padding: 2rem; }
h1 { font-size: 1.75rem; }
button { padding: 0.5rem 1rem; cursor: pointer; }
`;

export const PREVIEW_JS = `(function () {
  var n = 0;
  var btn = document.getElementById("counter");
  if (btn) {
    btn.addEventListener("click", function () {
      n += 1;
      btn.textContent = "Clicked " + n + " times";
    });
  }
})();
`;

export interface PreviewComment {
  body: string;
  css_selector: string;
  tag_chain?: string[];
  outer_html?: string;
  resolved?: boolean;
  author_identity?: string;
}

/**
 * Create a *preview* review (review_type: "preview") via the API and return
 * { token, url, deleteToken }.
 *
 * Posts an inline html+css+js page plus any DOM-anchored comments. This keeps
 * the preview spec self-contained — it does not depend on the dev/test seed
 * (token "preview-demo-0000"), which the MIX_ENV=test Playwright webServer may
 * not have run.
 *
 * Each comment is stored as a file-scoped comment with a dom_anchor. The
 * comment changeset requires `dom_anchor.pathname` and `dom_anchor.css_selector`
 * to be strings, so both are always supplied.
 */
export async function createPreviewReview(
  request: APIRequestContext,
  opts: {
    htmlFile?: string;
    html?: string;
    css?: string;
    js?: string;
    comments?: PreviewComment[];
    cliArgs?: string[];
  } = {}
) {
  const htmlFile = opts.htmlFile ?? "index.html";
  // Assets live next to the entry HTML (crit keys them under its directory),
  // so the page's relative refs resolve for a nested entry path too.
  const slash = htmlFile.lastIndexOf("/");
  const assetDir = slash >= 0 ? htmlFile.slice(0, slash + 1) : "";

  const files = [
    { path: htmlFile, content: opts.html ?? PREVIEW_HTML, status: "modified" },
    { path: assetDir + "style.css", content: opts.css ?? PREVIEW_CSS, status: "modified" },
    { path: assetDir + "app.js", content: opts.js ?? PREVIEW_JS, status: "modified" },
  ];

  const comments = (opts.comments ?? []).map((c) => ({
    start_line: 0,
    end_line: 0,
    body: c.body,
    scope: "file",
    file_path: htmlFile,
    resolved: c.resolved ?? false,
    author_identity: c.author_identity,
    dom_anchor: {
      pathname: "/" + htmlFile,
      css_selector: c.css_selector,
      tag_chain: c.tag_chain ?? [],
      outer_html: c.outer_html ?? "",
    },
  }));

  const body: Record<string, unknown> = {
    review_type: "preview",
    review_round: 0,
    files,
  };
  if (comments.length) body.comments = comments;
  if (opts.cliArgs) body.cli_args = opts.cliArgs;

  const res = await request.post(`${BASE_URL}/api/reviews`, { data: body });
  expect(res.status()).toBe(201);
  const data = await res.json();
  const token = (data.url as string).split("/r/")[1];
  return {
    token,
    url: data.url as string,
    deleteToken: data.delete_token as string,
    htmlFile,
  };
}

/**
 * Navigate to a preview review and wait for the PreviewMode chrome + iframe.
 * Returns a FrameLocator scoped to the preview iframe.
 */
export async function loadPreview(page: Page, token: string) {
  await page.goto(`/r/${token}`);
  await page.waitForSelector("#crit-preview-layout #critPreviewIframe", {
    timeout: 15_000,
  });
  // Wait for the hook's init to point the iframe at the raw HTML route.
  await page.waitForFunction(
    () => {
      const f = document.querySelector(
        "#critPreviewIframe"
      ) as HTMLIFrameElement | null;
      return !!f && /\/raw\//.test(f.src || "");
    },
    { timeout: 15_000 }
  );
  return page.frameLocator("#critPreviewIframe");
}

/**
 * Create a standard multi-file review used by multi-file and viewed specs.
 */
export async function createMultiFileReview(request: APIRequestContext) {
  const paragraphs = (label: string) =>
    Array.from(
      { length: 20 },
      (_, index) => `${label} paragraph ${index + 1}.`
    ).join("\n\n");

  return createReview(request, {
    files: [
      {
        path: "src/main.ts",
        content: paragraphs("Main"),
      },
      {
        path: "src/utils.ts",
        content: paragraphs("Utils"),
      },
      {
        path: "README.md",
        content: `# My Project\n\n${paragraphs("README")}`,
      },
    ],
  });
}

/**
 * Delete a review via the API.
 */
export async function deleteReview(
  request: APIRequestContext,
  deleteToken: string
) {
  const res = await request.delete(`${BASE_URL}/api/reviews`, {
    data: { delete_token: deleteToken },
  });
  expect(res.status()).toBe(204);
}

/**
 * Add a comment to a review via the seed-comment test endpoint.
 */
export async function seedComment(
  request: APIRequestContext,
  token: string,
  opts: {
    body?: string;
    startLine?: number;
    endLine?: number;
    file?: string;
    scope?: string;
  } = {}
) {
  const data: Record<string, unknown> = {
    body: opts.body ?? "Test comment",
    start_line: opts.startLine ?? 1,
    end_line: opts.endLine ?? opts.startLine ?? 1,
    scope: opts.scope ?? "line",
  };

  if (opts.file) data.file = opts.file;

  const res = await request.post(
    `${BASE_URL}/api/reviews/${token}/seed-comment`,
    { data }
  );
  expect(res.status()).toBe(200);
  return res.json();
}

/**
 * Navigate to a review page and wait for the document to render.
 *
 * For code files this also waits for Pierre to mount (diffs-container gets
 * data-crit-path in onPostRender, which is when the range-tint stylesheet is
 * adopted) and for Shiki tokens to land (async worker pool). Without this,
 * tint/backgroundColor assertions and hover "+" checks race the worker and
 * flake (see code-files.spec.ts:192, :224 and pierre-dom.spec.ts).
 */
export async function loadReview(page: Page, token: string) {
  await page.goto(`/r/${token}`);
  // Wait for the LiveView to connect and the document renderer to initialize:
  // a rendered markdown block, or a line of a code file (Pierre, shadow DOM —
  // Playwright's CSS engine pierces open shadow roots).
  await page.waitForSelector(
    "#document-renderer .line-block, #document-renderer .crit-code-file [data-line]",
    { timeout: 15_000 }
  );
  // When code files are present, wait for Pierre's post-render mount + Shiki
  // highlighting so later assertions see a stable DOM.
  if ((await page.locator(".crit-code-file").count()) > 0) {
    await expect
      .poll(() => page.locator("diffs-container[data-crit-path]").count(), {
        timeout: 15_000,
      })
      .toBeGreaterThan(0);
    await expect
      .poll(
        () =>
          page
            .locator('.crit-code-file [data-line] span[style*="--diffs-token"]')
            .count(),
        { timeout: 15_000 }
      )
      .toBeGreaterThan(0);
  }
}

/**
 * A code file's rendered view (Pierre File). Its lines live in a shadow root;
 * Playwright locators pierce it.
 */
export function codeFile(page: Page, path: string) {
  return page.locator(`.crit-code-file[data-file-path="${path}"]`);
}

/** The content cell of line `n` of a code file. */
export function codeLine(page: Page, path: string, n: number) {
  return codeFile(page, path).locator(`[data-content] > [data-line="${n}"]`);
}

/** Hover a code line so Pierre shows its gutter "+" (crit: hoverLine).
 *
 * Pierre replaces its line elements when highlighting lands or annotations
 * change, which drops a hover that landed on the old element. Retry until the
 * hover lands on the current element and the utility button is visible, and
 * scroll the line into view first so the hover position is stable on CI.
 */
export async function hoverCodeLine(page: Page, path: string, n: number, opts: { commentable?: boolean } = {}) {
  // Pierre replaces its line elements when highlighting lands or annotations
  // change; retry until the hover lands on the current element.
  await expect(async () => {
    await codeLine(page, path, n).scrollIntoViewIfNeeded({ timeout: 2_000 });
    await codeLine(page, path, n).hover({ timeout: 2_000 });
    if (opts.commentable !== false) {
      await expect(codeFile(page, path).locator("[data-utility-button]")).toBeVisible({ timeout: 1_000 });
    }
  }).toPass({ timeout: 15_000 });
}

/** Open a comment form on a code line through the gutter "+" (crit: openLineComment).
 *
 * Retries hover + click + form-visible as one unit: Pierre can replace the
 * utility button between a successful hover and the click, so hovering once
 * outside the retry (then clicking) flakes.
 */
export async function openCodeLineComment(page: Page, path: string, n: number) {
  await expect(async () => {
    await codeLine(page, path, n).scrollIntoViewIfNeeded({ timeout: 2_000 });
    await codeLine(page, path, n).hover({ timeout: 2_000 });
    await expect(codeFile(page, path).locator("[data-utility-button]")).toBeVisible({ timeout: 2_000 });
    await codeFile(page, path).locator("[data-utility-button]").click({ timeout: 2_000 });
    await expect(page.locator(".comment-form textarea").last()).toBeVisible({ timeout: 2_000 });
  }).toPass({ timeout: 20_000 });
}

/**
 * Drag from the gutter "+" of `fromLine` to the line-number cell `toSelector`
 * to comment on a range (e.g. "Comment on Lines 9–11").
 *
 * The whole hover + boundingBox + mouse sequence runs inside one toPass
 * retry: Pierre re-renders drop the hover and null out bounding boxes, so
 * reading the boxes outside the retry flakes (boundingBox null, utility not
 * found). Early-exits when the expected form header is already visible so a
 * retry after a successful drag does not open a second form.
 */
export async function dragCodeRange(
  page: Page,
  path: string,
  fromLine: number,
  toSelector: string,
  expectedHeader: string
) {
  await expect(async () => {
    if (await page.locator(".comment-form-header", { hasText: expectedHeader }).count()) {
      await expect(page.locator(".comment-form-header")).toHaveText(expectedHeader, { timeout: 2_000 });
      return;
    }
    await codeLine(page, path, fromLine).scrollIntoViewIfNeeded({ timeout: 2_000 });
    await codeLine(page, path, fromLine).hover({ timeout: 2_000 });
    const utility = codeFile(page, path).locator("[data-utility-button]");
    await expect(utility).toBeVisible({ timeout: 2_000 });
    const to = codeFile(page, path).locator(toSelector);
    await expect(to).toBeVisible({ timeout: 2_000 });
    const start = await utility.boundingBox();
    const end = await to.boundingBox();
    expect(start).not.toBeNull();
    expect(end).not.toBeNull();
    await page.mouse.move(start!.x + start!.width / 2, start!.y + start!.height / 2);
    await page.mouse.down();
    await page.mouse.move(start!.x + start!.width / 2, end!.y + end!.height / 2, { steps: 6 });
    await page.mouse.up();
    await expect(page.locator(".comment-form-header")).toHaveText(expectedHeader, { timeout: 5_000 });
  }).toPass({ timeout: 20_000 });
}

/** Line numbers of a code file that carry Pierre's line selection (keyboard focus). */
export async function selectedCodeLines(page: Page, path: string) {
  return codeFile(page, path).evaluate((el) => {
    const root = el.querySelector("diffs-container")?.shadowRoot;
    if (!root) return [];
    return Array.from(root.querySelectorAll("[data-content] > [data-line][data-selected-line]"))
      .map((line) => Number((line as HTMLElement).dataset.line));
  });
}

/**
 * Drag from one markdown gutter to another to comment on a range.
 *
 * Reads both bounding boxes inside a single toPass retry with visible +
 * scrolled checks so a layout shift between the two reads cannot null one
 * out. Early-exits when a comment form is already open (retry after a
 * successful drag).
 */
export async function dragGutterRange(page: Page, from: Locator, to: Locator) {
  await expect(async () => {
    if (await page.locator(".comment-form").count()) return;
    await expect(from).toBeVisible({ timeout: 2_000 });
    await expect(to).toBeVisible({ timeout: 2_000 });
    await from.scrollIntoViewIfNeeded({ timeout: 2_000 });
    await to.scrollIntoViewIfNeeded({ timeout: 2_000 });
    const start = await from.boundingBox();
    const end = await to.boundingBox();
    expect(start).not.toBeNull();
    expect(end).not.toBeNull();
    await page.mouse.move(start!.x + start!.width / 2, start!.y + start!.height / 2);
    await page.mouse.down();
    await page.mouse.move(end!.x + end!.width / 2, end!.y + end!.height / 2, { steps: 5 });
    await page.mouse.up();
    await expect(page.locator(".comment-form")).toBeVisible({ timeout: 5_000 });
  }).toPass({ timeout: 15_000 });
}

/**
 * Wait for a comment card to appear in the document.
 */
export async function waitForCommentCard(page: Page, bodyText?: string) {
  if (bodyText) {
    await expect(
      page.locator(".comment-card").filter({ hasText: bodyText })
    ).toBeVisible({ timeout: 10_000 });
  } else {
    await expect(page.locator(".comment-card").first()).toBeVisible({
      timeout: 10_000,
    });
  }
}

/**
 * Open the settings overlay via the header toggle and switch to a tab.
 */
export async function openSettingsPane(
  page: Page,
  tab: "settings" | "shortcuts" = "settings"
) {
  await page.locator("#settingsToggle").click();
  await expect(page.locator("#settingsOverlay.active")).toBeVisible({
    timeout: 5_000,
  });
  await page.locator(`.settings-tab[data-tab="${tab}"]`).click();
}

/**
 * Add a comment via the UI (click gutter, type, submit with Ctrl+Enter).
 * The comment is owned by the current session identity, so edit/delete/resolve
 * buttons will be visible.
 *
 * @param waitText - text to wait for in the comment card. Use when the body
 *   contains markdown that transforms (e.g. `**bold**` renders as `<strong>`),
 *   so the raw body won't appear as text in the card.
 */
export async function addCommentViaUI(
  page: Page,
  body: string,
  opts: { lineIndex?: number; waitText?: string } = {}
) {
  // Markdown documents comment from the line gutter; a review of code files
  // only comments through Pierre's gutter "+" on line lineIndex + 1.
  const gutters = page.locator(".line-gutter");
  if ((await gutters.count()) > 0) {
    await gutters.nth(opts.lineIndex ?? 0).click();
  } else {
    const path = await page.locator(".crit-code-file").first().getAttribute("data-file-path");
    await openCodeLineComment(page, path!, (opts.lineIndex ?? 0) + 1);
  }

  const textarea = page.locator(".comment-form textarea");
  await expect(textarea).toBeVisible({ timeout: 5_000 });
  await textarea.fill(body);
  await textarea.press("Control+Enter");

  if (opts.waitText) {
    await waitForCommentCard(page, opts.waitText);
  } else {
    await waitForCommentCard(page, body);
  }
}

// ---- Users, orgs, service accounts (dev/test seed endpoints) ---------------
//
// Shapes are documented in CLAUDE.md ("Test/dev seeding") and exercised by
// test/crit_web/controllers/seed_controller_test.exs.

export interface SeededUser {
  user_id: string;
  name: string;
  email: string;
  /** A CLI bearer token (crit_...) for the user. */
  token: string;
}

export interface SeededServiceAccount {
  service_account_id: string;
  name: string;
  /** "<name>[bot]" */
  display_name: string;
  org_slug: string;
  /** Plaintext crit_sa_ token. */
  token: string;
  token_id: string;
  scopes: string[];
  expires_at: string | null;
  webhook_url: string | null;
  webhook_secret: string | null;
}

export const ALL_SA_SCOPES = [
  "reviews:read",
  "reviews:write",
  "reviews:delete",
  "comments:read",
  "comments:write",
];

/** Authorization header for a bearer token (user crit_ or service crit_sa_). */
export function bearer(token: string) {
  return { Authorization: `Bearer ${token}` };
}

/** A unique suffix for names and slugs, so reruns on a reused DB don't clash. */
export function uniq(prefix: string) {
  return `${prefix}-${Date.now().toString(36)}${Math.floor(Math.random() * 1e6).toString(36)}`;
}

export async function seedUser(request: APIRequestContext, name = "Test User"): Promise<SeededUser> {
  const res = await request.post(`${BASE_URL}/api/test/seed-user`, { data: { name } });
  expect(res.status()).toBe(200);
  return res.json();
}

/** Creates an org with `adminUserId` as its admin. */
export async function seedOrg(request: APIRequestContext, adminUserId: string, name = "Test Org") {
  const res = await request.post(`${BASE_URL}/api/test/seed-org`, {
    data: { user_id: adminUserId, name, slug: uniq("org") },
  });
  expect(res.status()).toBe(200);
  return (await res.json()) as { id: string; name: string; slug: string };
}

export async function seedOrgMember(
  request: APIRequestContext,
  orgSlug: string,
  userId: string,
  role: "member" | "admin" = "member"
) {
  const res = await request.post(`${BASE_URL}/api/test/seed-org-member`, {
    data: { org_slug: orgSlug, user_id: userId, role },
  });
  expect(res.status()).toBe(200);
}

/**
 * Creates a service account (or, with serviceAccountId, another token for
 * one) in an org. `expires`: days, "never", or an ISO date (past allowed).
 */
export async function seedServiceAccount(
  request: APIRequestContext,
  orgSlug: string,
  opts: {
    name?: string;
    scopes?: string[];
    expires?: number | string;
    tokenName?: string;
    webhookUrl?: string;
    serviceAccountId?: string;
  } = {}
): Promise<SeededServiceAccount> {
  const res = await request.post(`${BASE_URL}/api/test/seed-service-account`, {
    data: {
      org_slug: orgSlug,
      name: opts.name ?? uniq("agent"),
      scopes: opts.scopes,
      expires: opts.expires,
      token_name: opts.tokenName,
      webhook_url: opts.webhookUrl,
      service_account_id: opts.serviceAccountId,
    },
  });
  expect(res.status(), await res.text()).toBe(200);
  return res.json();
}

export async function expireToken(request: APIRequestContext, tokenId: string) {
  const res = await request.post(`${BASE_URL}/api/test/seed-expire-token`, { data: { token_id: tokenId } });
  expect(res.status()).toBe(200);
}

export async function revokeToken(request: APIRequestContext, tokenId: string) {
  const res = await request.post(`${BASE_URL}/api/test/seed-revoke-token`, { data: { token_id: tokenId } });
  expect(res.status()).toBe(200);
}

/** Logs the browser context in as a seeded user (session cookie). */
export async function loginAs(page: Page, userId: string) {
  const res = await page.request.get(`${BASE_URL}/test/login-as/${userId}`);
  expect(res.status()).toBe(200);
}

/**
 * Shares a review as a bearer caller (a user or a service account). `org`
 * puts it in an org; a service account's review always lands in its org.
 */
export async function createReviewAs(
  request: APIRequestContext,
  token: string,
  opts: {
    files?: Array<{ path: string; content: string }>;
    comments?: Array<Record<string, unknown>>;
    org?: string;
    visibility?: "organization" | "unlisted" | "public";
  } = {}
) {
  const data: Record<string, unknown> = {
    files: opts.files ?? [
      { path: "plan.md", content: "# Plan\n\nStep one\nStep two\nStep three\n" },
    ],
    review_round: 0,
  };
  if (opts.comments) data.comments = opts.comments;
  if (opts.org) data.org = opts.org;
  if (opts.visibility) data.visibility = opts.visibility;

  const res = await request.post(`${BASE_URL}/api/reviews`, { data, headers: bearer(token) });
  expect(res.status(), await res.text()).toBe(201);
  const body = await res.json();
  return {
    token: (body.url as string).split("/r/")[1],
    url: body.url as string,
    deleteToken: body.delete_token as string,
  };
}

/** Shares new content for a review (bumps the round). */
export async function updateReviewAs(
  request: APIRequestContext,
  token: string | null,
  reviewToken: string,
  deleteToken: string,
  files: Array<{ path: string; content: string }>
) {
  const res = await request.put(`${BASE_URL}/api/reviews/${reviewToken}`, {
    data: { delete_token: deleteToken, files },
    headers: token ? bearer(token) : {},
  });
  expect(res.status(), await res.text()).toBe(200);
}

/**
 * A remote reviewer (user or service account) acts on a review: writes
 * `comments` as drafts, then submits a response that publishes them, unless
 * `pending` is set.
 */
export async function seedResponse(
  request: APIRequestContext,
  reviewToken: string,
  opts: {
    userId?: string;
    serviceAccountId?: string;
    state?: "commented" | "approved" | "changes_requested";
    body?: string;
    comments?: Array<{ body: string; file?: string; start_line?: number; end_line?: number; scope?: string }>;
    pending?: boolean;
    reviewRound?: number;
  }
) {
  // Comment and Request changes need a summary or a draft (else the server
  // answers 422 nothing_to_send), so a bare one gets a default summary.
  const needsBody = opts.state !== "approved" && !opts.body && !opts.comments?.length && !opts.pending;
  const res = await request.post(`${BASE_URL}/api/reviews/${reviewToken}/seed-response`, {
    data: {
      user_id: opts.userId,
      service_account_id: opts.serviceAccountId,
      state: opts.state,
      body: needsBody ? "Seeded summary" : opts.body,
      comments: opts.comments,
      pending: opts.pending,
      review_round: opts.reviewRound,
    },
  });
  expect(res.status(), await res.text()).toBe(200);
  return (await res.json()) as {
    response: null | { id: string; state: string; review_round: number; author: string; comment_ids: string[] };
    comments: Array<{ id: string; body: string; pending: boolean }>;
  };
}

/** Opens the comments panel (where the response history lives). */
export async function openCommentsPanel(page: Page) {
  await page.locator("#comment-count").click();
  const panel = page.locator(".comments-panel");
  await expect(panel).toHaveClass(/comments-panel-open/);
  return panel;
}

/**
 * Finishes a review from the "Finish review" dialog (the caret half of the
 * header control). `stateLabel`: "Comment", "Approve" or "Request changes".
 */
export async function submitResponseViaUI(
  page: Page,
  stateLabel: "Comment" | "Approve" | "Request changes",
  summary = ""
) {
  await page.locator("#responseToggle").click();
  const dialog = page.locator("#responseDialog");
  await expect(dialog).toBeVisible();
  if (summary) await dialog.locator("#responseSummary").fill(summary);
  // The radios are visually hidden; the row is the click target.
  const row = dialog.locator(".crit-response-state", { hasText: stateLabel });
  await row.click();
  await expect(row.locator("input")).toBeChecked();
  await dialog.locator("#responseSubmit").click();
  await expect(dialog).toBeHidden();
}

/** Checks one response history entry: author, verb and (optional) round. */
export async function expectHistoryItem(
  item: Locator,
  { author, verb, round }: { author: string; verb: string; round?: string | null }
) {
  await expect(item.locator(".crit-author-name")).toHaveText(author);
  await expect(item.locator(".crit-response-verb")).toHaveText(verb);
  if (round === null) await expect(item.locator(".crit-response-round")).toHaveCount(0);
  else if (round !== undefined) await expect(item.locator(".crit-response-round")).toHaveText(round);
}

// ---- Webhooks and notifications (dev/test seed endpoints) -------------------

export interface WebhookDeliveryRow {
  id: string;
  event: string;
  status: "pending" | "delivered" | "failed";
  attempts: number;
  last_status_code: number | null;
  last_error: string | null;
  delivered_at: string | null;
  payload: Record<string, any>;
}

export async function webhookDeliveries(request: APIRequestContext, serviceAccountId: string) {
  const res = await request.get(`${BASE_URL}/api/test/webhook-deliveries`, {
    params: { service_account_id: serviceAccountId },
  });
  expect(res.status()).toBe(200);
  return (await res.json()) as {
    webhook_disabled_at: string | null;
    webhook_failing_since: string | null;
    deliveries: WebhookDeliveryRow[];
  };
}

/** Makes scheduled and retryable webhook jobs due now (skips the backoff). */
export async function runWebhookJobs(request: APIRequestContext) {
  const res = await request.post(`${BASE_URL}/api/test/seed-run-webhook-jobs`);
  expect(res.status()).toBe(200);
  return ((await res.json()) as { jobs: number }).jobs;
}

export async function setWebhookFailingSince(request: APIRequestContext, serviceAccountId: string, daysAgo: number) {
  const res = await request.post(`${BASE_URL}/api/test/seed-webhook-failing-since`, {
    data: { service_account_id: serviceAccountId, days_ago: daysAgo },
  });
  expect(res.status()).toBe(200);
}

/** Sets the stub DNS answers of `host`: one list of IPs per lookup, the last repeats. */
export async function setWebhookDns(request: APIRequestContext, host: string, lookups: string[][]) {
  const res = await request.post(`${BASE_URL}/api/test/seed-webhook-dns`, { data: { host, lookups } });
  expect(res.status()).toBe(200);
}

/** Server-wide WEBHOOK_ALLOW_PRIVATE_HOSTS. Returns the previous value; restore it. */
export async function setAllowPrivateHosts(request: APIRequestContext, value: boolean) {
  const res = await request.post(`${BASE_URL}/api/test/seed-webhook-config`, {
    data: { allow_private_hosts: value },
  });
  expect(res.status()).toBe(200);
  return ((await res.json()) as { previous: boolean }).previous;
}

/** Server-wide discussion notifications. Returns the previous value; restore it. */
export async function setNotificationsEnabled(request: APIRequestContext, enabled: boolean) {
  const res = await request.post(`${BASE_URL}/api/test/seed-notifications`, { data: { enabled } });
  expect(res.status()).toBe(200);
  return ((await res.json()) as { previous: boolean }).previous;
}

/** Notification batches recorded for a review, with their comment ids. */
export async function reviewNotifications(request: APIRequestContext, reviewToken: string) {
  const res = await request.get(`${BASE_URL}/api/reviews/${reviewToken}/test-notifications`);
  expect(res.status()).toBe(200);
  return (await res.json()) as Array<{ recipient_user_id: string; status: string; comment_ids: string[] }>;
}
