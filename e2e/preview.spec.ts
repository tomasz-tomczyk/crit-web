import { test, expect, type FrameLocator } from "@playwright/test";
import {
  createPreviewReview,
  deleteReview,
  loadPreview,
} from "./helpers";

// E2E coverage for hosted preview mode (CRI-78).
//
// The review surface for a `review_type: "preview"` review is rendered by the
// PreviewMode hook (assets/js/preview-mode.js): an iframe loading the shared
// static page from /r/:token/raw/<index.html>, a viewport toggle, a
// navigate/pin mode toggle, and a persistent comment side panel with
// DOM-anchored cards.
//
// Each test creates its own preview review via the API helper, so the suite is
// self-contained and does not depend on the dev/test seed.
//
// Cross-frame note: the vendored agent (priv/static/preview-agent/*) is injected
// into the iframe HTML by raw_controller and drives selection/pin behaviour from
// *inside* the frame. The deterministic, host-side behaviours (load, card
// render, viewport, resolve, reply, reload-persist) are asserted directly. The
// in-iframe Pin-to-create flow depends on the agent booting + cross-frame
// postMessage and is covered separately.

test.describe("Preview mode", () => {
  let token: string;
  let deleteToken: string;
  let htmlFile: string;

  test.afterEach(async ({ request }) => {
    if (deleteToken) await deleteReview(request, deleteToken);
  });

  test("loads the shared page in an iframe with chrome and panel", async ({
    page,
    request,
  }) => {
    const review = await createPreviewReview(request);
    token = review.token;
    deleteToken = review.deleteToken;
    htmlFile = review.htmlFile;

    const frame = await loadPreview(page, token);

    // Host chrome is present.
    await expect(page.locator("#crit-preview-layout")).toBeVisible();
    await expect(page.locator("#critPreviewViewport")).toBeVisible();
    await expect(page.locator("#critPreviewMode")).toBeVisible();
    await expect(page.locator('#critPreviewMode button[data-mode="navigate"]')).toHaveText("Browse");
    await expect(page.locator('#critPreviewMode button[data-mode="pin"]')).toContainText("Comment");
    await expect(page.locator("#critPreviewModeHint")).toHaveAttribute("data-mode", "navigate");
    await expect(page.locator("#critPreviewModeHintState")).toHaveText("Browsing");
    await expect(page.locator("#critPreviewModeHintText")).toContainText("Press");
    await expect(page.locator("#critPreviewModeHintText")).toContainText("Comment");

    // The iframe points at the raw HTML route for this review.
    const src = await page.locator("#critPreviewIframe").getAttribute("src");
    expect(src).toContain(`/r/${token}/raw/${htmlFile}`);

    // The shared page's content (and its JS) render inside the frame.
    await expect(frame.locator("#hero")).toHaveText("Preview Demo Heading");
    await expect(frame.locator("#counter")).toHaveText("Clicked 0 times");
  });

  test("a nested entry path loads with its assets, title and pin file (#983)", async ({
    page,
    request,
  }) => {
    // A space in a segment proves the iframe URL is encoded per segment.
    const entry = "artifacts/my reports/docs-minimize.html";
    const review = await createPreviewReview(request, {
      htmlFile: entry,
      cliArgs: ["preview", entry],
    });
    token = review.token;
    deleteToken = review.deleteToken;

    const frame = await loadPreview(page, token);

    // The iframe loads the entry from its original path: slashes intact, each
    // segment encoded.
    const src = await page.locator("#critPreviewIframe").getAttribute("src");
    expect(src).toContain(`/r/${token}/raw/artifacts/my%20reports/docs-minimize.html`);

    // Relative style.css / app.js resolve next to the entry: CSS applies and
    // the script runs.
    await expect(frame.locator("#hero")).toHaveText("Preview Demo Heading");
    await expect(frame.locator("#counter")).toHaveCSS("cursor", "pointer");
    await frame.locator("#counter").click();
    await expect(frame.locator("#counter")).toHaveText("Clicked 1 times");

    // The review is titled by the original path, not index.html.
    await expect(page).toHaveTitle(new RegExp(entry.replace(/[.]/g, "\\.")));

    // A new pin is stored against the entry path and grouped under it.
    const pinBtn = page.locator('#critPreviewMode button[data-mode="pin"]');
    await expect(pinBtn).toBeEnabled({ timeout: 15_000 });
    await pinBtn.click();
    await frame.locator("#hero").click();
    const composer = page.locator(".crit-preview-composer-body");
    await expect(composer).toBeVisible({ timeout: 10_000 });
    await composer.fill("Pin on nested preview");
    await page.locator(".crit-preview-composer-save").click();

    await expect(
      page.locator("#critPreviewPanelBody .comments-panel-file-name")
    ).toHaveText("/" + entry);

    await expect(async () => {
      const res = await request.get(`/api/reviews/${token}/comments`);
      expect(res.ok()).toBeTruthy();
      const comments = await res.json();
      expect(comments).toHaveLength(1);
      expect(comments[0].file_path).toBe(entry);
    }).toPass({ timeout: 10_000 });
  });

  test("custom pin shortcut can be set and used from preview mode", async ({
    page,
    request,
  }) => {
    const review = await createPreviewReview(request);
    token = review.token;
    deleteToken = review.deleteToken;

    await loadPreview(page, token);
    const pin = page.locator('#critPreviewMode button[data-mode="pin"]');
    await expect(pin).toBeEnabled({ timeout: 10_000 });

    await pin.click();
    await page.keyboard.press("Escape");
    await expect(pin).not.toHaveClass(/crit-toggle-btn--active/);

    await page.locator("#settingsToggle").click();
    await page.locator('.settings-tab[data-tab="shortcuts"]').click();
    await page.locator('[data-shortcut-id="toggle_pin_mode"]').click();
    await page.keyboard.press("x");
    await page.locator("#settingsOverlay").click({ position: { x: 10, y: 10 } });

    await page.keyboard.press("p");
    await expect(pin).not.toHaveClass(/crit-toggle-btn--active/);
    await page.keyboard.press("x");
    await expect(pin).toHaveClass(/crit-toggle-btn--active/);
    await expect(pin).toHaveText("x · Comment");
    await expect(page.locator("#critPreviewModeHint")).toHaveAttribute("data-mode", "pin");
    await expect(page.locator("#critPreviewModeHintState")).toHaveText("Commenting");

    const frame = page.frameLocator("#critPreviewIframe");
    await page.keyboard.press("x");
    await frame.locator("#hero").click();
    await page.keyboard.press("x");
    await expect(pin).toHaveClass(/crit-toggle-btn--active/);

    await page.keyboard.press("?");
    await expect(page.locator('[data-shortcut-id="toggle_pin_mode"]')).toContainText("x");
    await page.locator(".shortcut-reset-all").click();
    await expect(pin).toHaveText("p · Comment");
  });

  test("existing dom-anchored comment shows as a card and matches the badge", async ({
    page,
    request,
  }) => {
    const review = await createPreviewReview(request, {
      comments: [
        {
          body: "Tighten this heading copy",
          css_selector: "#hero",
          tag_chain: ["body", "main", "h1"],
        },
      ],
    });
    token = review.token;
    deleteToken = review.deleteToken;

    await loadPreview(page, token);

    const card = page
      .locator("#critPreviewPanelBody .comment-card")
      .filter({ hasText: "Tighten this heading copy" });
    await expect(card).toBeVisible({ timeout: 10_000 });

    // Badge counts dom-anchored comments.
    await expect(page.locator("#commentsPanelCountBadge")).toHaveText("1");
  });

  test("viewport toggle changes the iframe frame width", async ({
    page,
    request,
  }) => {
    const review = await createPreviewReview(request);
    token = review.token;
    deleteToken = review.deleteToken;

    await loadPreview(page, token);

    // Measure the frame's rendered width via offsetWidth — the hook sets the
    // frame's width as an inline style per viewport preset. (boundingBox() is
    // unreliable here because the desktop preset is wider than the browser
    // viewport.)
    const frameWidth = () =>
      page.evaluate(
        () =>
          (document.querySelector("#critPreviewFrame") as HTMLElement)
            ?.offsetWidth ?? 0
      );

    // Default viewport is desktop (1280px wide).
    await expect.poll(frameWidth).toBeGreaterThan(1000);

    await page
      .locator('#critPreviewViewport button[data-viewport="mobile"]')
      .click();

    // Mobile preset is 390px wide.
    await expect.poll(frameWidth).toBeLessThan(500);
  });

  test("an open comment and a resolved comment render with the right state", async ({
    page,
    request,
  }) => {
    // Resolving from the panel is an authenticated action: Reviews can only be
    // resolved by the review owner or the comment author (see
    // Reviews.can_resolve_comment?/3). A comment created via the API is owned by
    // the "imported" identity, not the anonymous browser session, so the session
    // cannot resolve it — that path is exercised by the Pin flow (which creates a
    // session-owned comment) once the in-iframe agent is reachable; see the
    // fixme on "pin mode" below. Here we assert the deterministic half: the
    // panel renders open vs. resolved comments with the correct resolved-card
    // class, and resolve is gated off for this non-author session.
    const review = await createPreviewReview(request, {
      comments: [
        { body: "Open comment here", css_selector: "#hero" },
        {
          body: "Already resolved here",
          css_selector: "#counter",
          resolved: true,
        },
      ],
    });
    token = review.token;
    deleteToken = review.deleteToken;

    await loadPreview(page, token);

    const openCard = page
      .locator("#critPreviewPanelBody .comment-card")
      .filter({ hasText: "Open comment here" });
    await expect(openCard).toBeVisible({ timeout: 10_000 });
    await expect(openCard).not.toHaveClass(/resolved-card/);
    // These API-created comments are owned by "imported", not the anonymous
    // browser session, so resolve is gated off — assert the button is absent
    // (verifies ownership gating; the authorised path is the Pin flow below).
    await expect(openCard.locator(".resolve-btn")).toHaveCount(0);

    const resolvedCard = page
      .locator("#critPreviewPanelBody .comment-card.resolved-card")
      .filter({ hasText: "Already resolved here" });
    await expect(resolvedCard).toBeVisible({ timeout: 10_000 });
    await expect(resolvedCard.locator(".resolve-btn")).toHaveCount(0);
  });

  test("filter pills narrow the panel to open / resolved comments", async ({
    page,
    request,
  }) => {
    const review = await createPreviewReview(request, {
      comments: [
        { body: "An open one", css_selector: "#hero" },
        { body: "A resolved one", css_selector: "#counter", resolved: true },
      ],
    });
    token = review.token;
    deleteToken = review.deleteToken;

    await loadPreview(page, token);

    const pills = page.locator("#commentsFilterPill");
    await expect(pills).toBeVisible({ timeout: 10_000 });
    await expect(pills.locator('[data-filter="all"] .filter-count')).toHaveText(
      "2"
    );
    await expect(
      pills.locator('[data-filter="open"] .filter-count')
    ).toHaveText("1");
    await expect(
      pills.locator('[data-filter="resolved"] .filter-count')
    ).toHaveText("1");

    const cards = page.locator("#critPreviewPanelBody .comment-card");

    // Open filter → only the open comment shows.
    await pills.locator('[data-filter="open"]').click();
    await expect(cards).toHaveCount(1);
    await expect(cards.filter({ hasText: "An open one" })).toBeVisible();

    // Resolved filter → only the resolved comment shows.
    await pills.locator('[data-filter="resolved"]').click();
    await expect(cards).toHaveCount(1);
    await expect(cards.filter({ hasText: "A resolved one" })).toBeVisible();
  });

  test("reply from the panel adds a reply under the card", async ({
    page,
    request,
  }) => {
    const review = await createPreviewReview(request, {
      comments: [
        { body: "Please revisit this section", css_selector: "#hero" },
      ],
    });
    token = review.token;
    deleteToken = review.deleteToken;

    await loadPreview(page, token);

    const card = page
      .locator("#critPreviewPanelBody .comment-card")
      .filter({ hasText: "Please revisit this section" });
    await expect(card).toBeVisible({ timeout: 10_000 });

    // The shared reply composer is a collapsed input that expands to a textarea
    // on focus, then submits via the "Reply" button.
    await card.locator(".reply-input").click();
    const replyTextarea = card.locator(".reply-textarea");
    await expect(replyTextarea).toBeVisible({ timeout: 5_000 });
    await replyTextarea.fill("Agreed, will fix.");
    await card.locator(".reply-form-buttons .btn-primary").click();

    await expect(card.locator(".reply-body")).toContainText(
      "Agreed, will fix.",
      { timeout: 10_000 }
    );
  });

  test("comment and resolution persist across a reload", async ({
    page,
    request,
  }) => {
    const review = await createPreviewReview(request, {
      comments: [
        {
          body: "Persisted comment body",
          css_selector: "#hero",
          resolved: true,
        },
      ],
    });
    token = review.token;
    deleteToken = review.deleteToken;

    await loadPreview(page, token);

    const card = page
      .locator("#critPreviewPanelBody .comment-card")
      .filter({ hasText: "Persisted comment body" });
    await expect(card).toBeVisible({ timeout: 10_000 });
    await expect(card).toHaveClass(/resolved-card/);

    await page.reload();
    await loadPreview(page, token);

    const afterReload = page
      .locator("#critPreviewPanelBody .comment-card")
      .filter({ hasText: "Persisted comment body" });
    await expect(afterReload).toBeVisible({ timeout: 10_000 });
    await expect(afterReload).toHaveClass(/resolved-card/);
  });

  // End-to-end cross-frame create flow: the vendored agent (served from
  // /preview-agent/* via static_paths) boots inside the same-origin iframe,
  // posts agent-ready (enabling Pin), and on an in-frame click posts a selection
  // that opens the host composer; saving persists a DOM-anchored comment.
  test("pin mode: clicking an element in the iframe creates a comment", async ({
    page,
    request,
  }) => {
    const review = await createPreviewReview(request);
    token = review.token;
    deleteToken = review.deleteToken;

    const frame = await loadPreview(page, token);

    // Wait for the agent to boot — Pin is disabled until agent-ready.
    const pinBtn = page.locator(
      '#critPreviewMode button[data-mode="pin"]'
    );
    await expect(pinBtn).toBeEnabled({ timeout: 15_000 });
    // The shortcut is forwarded by the preview iframe, so it remains useful
    // after the reviewer has focused the page they are inspecting.
    await frame.locator("#hero").press("p");
    await expect(pinBtn).toHaveAttribute("aria-pressed", "true");

    // Click a known element inside the iframe; the agent posts a selection
    // back to the host, which opens the composer in the panel.
    await frame.locator("#hero").click();

    const composer = page.locator(".crit-preview-composer-body");
    await expect(composer).toBeVisible({ timeout: 10_000 });
    await composer.fill("Created via pin mode");
    await page.locator(".crit-preview-composer-save").click();

    const card = page
      .locator("#critPreviewPanelBody .comment-card")
      .filter({ hasText: "Created via pin mode" });
    await expect(card).toBeVisible({ timeout: 10_000 });
    await expect(page.locator("#commentsPanelCountBadge")).toHaveText("1");
  });

  test("pin composer survives a disconnected submit and retries after reconnect", async ({
    page,
    request,
  }) => {
    const pageErrors: Error[] = [];
    page.on("pageerror", (error) => pageErrors.push(error));

    const review = await createPreviewReview(request);
    token = review.token;
    deleteToken = review.deleteToken;

    const frame = await loadPreview(page, token);
    const pinBtn = page.locator('#critPreviewMode button[data-mode="pin"]');
    await expect(pinBtn).toBeEnabled({ timeout: 15_000 });
    await pinBtn.click();
    await frame.locator("#hero").click();

    const composer = page.locator(".crit-preview-composer-body");
    const save = page.locator(".crit-preview-composer-save");
    await expect(composer).toBeVisible({ timeout: 10_000 });
    await composer.fill("Keep this pinned comment through a disconnect");

    await page.evaluate(() => (window as any).liveSocket.disconnect());
    await expect(page.locator("#crit-preview-layout")).toHaveAttribute(
      "data-connection-state",
      "disconnected"
    );
    await save.click();

    await expect(page.locator(".crit-preview-composer-error")).toContainText(
      "couldn't confirm whether your change was saved",
      { timeout: 12_000 }
    );
    await expect(composer).toHaveValue("Keep this pinned comment through a disconnect");
    await expect(save).toBeEnabled();
    expect(pageErrors).toEqual([]);

    await page.evaluate(() => (window as any).liveSocket.connect());
    await expect(page.locator("#crit-preview-layout")).toHaveAttribute(
      "data-connection-state",
      "connected",
      { timeout: 12_000 }
    );
    await save.click();

    await expect(
      page.locator("#critPreviewPanelBody .comment-card").filter({
        hasText: "Keep this pinned comment through a disconnect",
      })
    ).toBeVisible({ timeout: 10_000 });
    expect(pageErrors).toEqual([]);
  });

  test("pin composer ignores repeated keyboard submits while acknowledgement is pending", async ({
    page,
    request,
  }) => {
    const review = await createPreviewReview(request);
    token = review.token;
    deleteToken = review.deleteToken;

    const frame = await loadPreview(page, token);
    const pinBtn = page.locator('#critPreviewMode button[data-mode="pin"]');
    await expect(pinBtn).toBeEnabled({ timeout: 15_000 });
    await pinBtn.click();
    await frame.locator("#hero").click();

    const composer = page.locator(".crit-preview-composer-body");
    await expect(composer).toBeVisible({ timeout: 10_000 });
    await composer.fill("Only create this pinned comment once");
    await page.evaluate(() => (window as any).liveSocket.enableLatencySim(750));

    await composer.press("Control+Enter");
    await page.locator('#critPreviewMode button[data-mode="navigate"]').click();
    await expect(pinBtn).toHaveAttribute("aria-pressed", "true");
    await expect(composer).toBeVisible();
    await composer.press("Control+Enter");

    const cards = page.locator("#critPreviewPanelBody .comment-card").filter({
      hasText: "Only create this pinned comment once",
    });
    await expect(cards).toHaveCount(1, { timeout: 10_000 });
    await page.evaluate(() => (window as any).liveSocket.disableLatencySim());
  });

  // Parity with crit #958 / PR #964: panel card click must ask the agent to
  // scroll the pinned element into view (keep-highlight with scroll: true),
  // not only outline it.
  test("clicking a pin card scrolls to and highlights its target element", async ({
    page,
    request,
  }) => {
    const review = await createPreviewReview(request, {
      comments: [
        {
          body: "Scroll me to the counter button",
          css_selector: "#counter",
          tag_chain: ["BODY", "MAIN", "BUTTON"],
          outer_html: '<button id="counter">Clicked 0 times</button>',
        },
      ],
    });
    token = review.token;
    deleteToken = review.deleteToken;

    const frame = await loadPreview(page, token);
    const pinBtn = page.locator('#critPreviewMode button[data-mode="pin"]');
    await expect(pinBtn).toBeEnabled({ timeout: 15_000 });

    const target = frame.locator("#counter");
    await expect(target).toBeVisible();
    // Push the pin target below the fold so card activation must scroll.
    await target.evaluate((el) => {
      const spacer = document.createElement("div");
      spacer.id = "__crit_pin_card_scroll_spacer";
      spacer.style.height = "1600px";
      el.parentElement?.insertBefore(spacer, el);
      window.scrollTo(0, 0);
    });
    await expect
      .poll(() =>
        target.evaluate((el) => el.getBoundingClientRect().top > window.innerHeight)
      )
      .toBe(true);

    const card = page
      .locator("#critPreviewPanelBody .comment-card")
      .filter({ hasText: "Scroll me to the counter button" });
    await expect(card).toBeVisible({ timeout: 10_000 });
    await card.click();

    await expect
      .poll(() =>
        target.evaluate((el) => {
          const rect = el.getBoundingClientRect();
          return (
            rect.top < window.innerHeight &&
            rect.bottom > 0 &&
            el.classList.contains("crit-live-pending-highlight")
          );
        })
      )
      .toBe(true);

    // The highlight stays until the reviewer dismisses it (crit#1259), and
    // Esc in the chrome ends it.
    await page.waitForTimeout(1_500);
    await expect(target).toHaveClass(/crit-live-pending-highlight/);
    await page.locator("body").press("Escape");
    await expect(target).not.toHaveClass(/crit-live-pending-highlight/);
  });
});
