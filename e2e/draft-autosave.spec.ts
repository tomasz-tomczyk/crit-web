import { test, expect } from "@playwright/test";
import {
  createReview,
  deleteReview,
  loadReview,
  waitForCommentCard,
} from "./helpers";

test.describe("Draft Autosave", () => {
  let token: string;
  let deleteToken: string;

  test.beforeEach(async ({ page, request }) => {
    const review = await createReview(request);
    token = review.token;
    deleteToken = review.deleteToken;

    // Clear any existing drafts from localStorage before each test
    await page.goto("/");
    await page.evaluate(() => {
      const keys = Object.keys(localStorage).filter((k) =>
        k.startsWith("crit-draft-")
      );
      keys.forEach((k) => localStorage.removeItem(k));
    });
  });

  test.afterEach(async ({ request }) => {
    await deleteReview(request, deleteToken);
  });

  test("typing in comment form saves draft to localStorage", async ({
    page,
  }) => {
    await loadReview(page, token);

    const gutter = page.locator(".line-gutter").first();
    await gutter.click();

    const textarea = page.locator(".comment-form textarea");
    await expect(textarea).toBeVisible({ timeout: 5_000 });
    await textarea.fill("Draft comment text");

    // Poll for debounced save to localStorage (500ms debounce + buffer)
    await expect(async () => {
      const keys = await page.evaluate(() =>
        Object.keys(localStorage).filter((k) => k.startsWith("crit-draft-"))
      );
      expect(keys.length).toBeGreaterThan(0);
    }).toPass({ timeout: 3_000 });

    // Check localStorage content
    const draft = await page.evaluate(() => {
      const keys = Object.keys(localStorage).filter((k) =>
        k.startsWith("crit-draft-")
      );
      if (keys.length === 0) return null;
      return JSON.parse(localStorage.getItem(keys[0])!);
    });

    expect(draft).not.toBeNull();
    expect(draft.body).toBe("Draft comment text");
    expect(draft.savedAt).toBeGreaterThan(0);
  });

  test("draft is restored on page reload", async ({ page }) => {
    await loadReview(page, token);

    // Open comment form and type
    const gutter = page.locator(".line-gutter").first();
    await gutter.click();

    const textarea = page.locator(".comment-form textarea");
    await expect(textarea).toBeVisible({ timeout: 5_000 });
    await textarea.fill("Saved draft for reload");

    // Wait for debounced save
    await expect(async () => {
      const keys = await page.evaluate(() =>
        Object.keys(localStorage).filter((k) => k.startsWith("crit-draft-"))
      );
      expect(keys.length).toBeGreaterThan(0);
    }).toPass({ timeout: 3_000 });

    // Reload the page
    await loadReview(page, token);

    // The comment form should be restored with the draft text
    const restoredTextarea = page.locator(".comment-form textarea");
    await expect(restoredTextarea).toBeVisible({ timeout: 5_000 });
    await expect(restoredTextarea).toHaveValue("Saved draft for reload");

    // Restoring must not consume the durable copy. A second reload without an
    // input event should restore the same draft again.
    await expect.poll(() =>
      page.evaluate(
        () => Object.keys(localStorage).filter((key) => key.startsWith("crit-draft-")).length
      )
    ).toBe(1);
    await loadReview(page, token);
    await expect(page.locator(".comment-form textarea")).toHaveValue("Saved draft for reload");
  });

  test("a line draft from an older round moves to the general comment box", async ({
    page,
  }) => {
    await loadReview(page, token);

    await page.locator(".line-gutter").first().click();
    const textarea = page.locator(".comment-form textarea");
    await expect(textarea).toBeVisible({ timeout: 5_000 });
    await textarea.fill("Draft from the old version");

    // The saved draft records the round it was written in.
    await expect.poll(() =>
      page.evaluate(() => {
        const key = Object.keys(localStorage).find((k) => k.startsWith("crit-draft-"));
        return key ? JSON.parse(localStorage.getItem(key)!).round : null;
      })
    ).not.toBeNull();

    // Pretend the author shared a new round since: the draft is now one behind.
    // The general comment box already has a saved draft of its own.
    const lineKey = await page.evaluate((t) => {
      const key = Object.keys(localStorage).find((k) => k.startsWith("crit-draft-"))!;
      const draft = JSON.parse(localStorage.getItem(key)!);
      draft.round = draft.round - 1;
      localStorage.setItem(key, JSON.stringify(draft));
      localStorage.setItem(
        `crit-draft-${t}-review`,
        JSON.stringify({ body: "General draft", savedAt: Date.now(), scope: "review" })
      );
      return key;
    }, token);

    await loadReview(page, token);

    // Not reopened on its lines; both texts are in the general comment box,
    // and its saved draft took them over from the line draft.
    await expect(page.locator("#document-renderer .comment-form")).toHaveCount(0);
    const general = page.locator("#reviewConversation .comment-form textarea");
    const both = "General draft\n\nDraft from the old version";
    await expect(general).toHaveValue(both, { timeout: 5_000 });
    const stored = await page.evaluate(
      ([t, k]) => ({
        line: localStorage.getItem(k),
        general: JSON.parse(localStorage.getItem(`crit-draft-${t}-review`) || "null")?.body,
      }),
      [token, lineKey]
    );
    expect(stored).toEqual({ line: null, general: both });

    // A reload keeps the text, and sending it clears the draft.
    await loadReview(page, token);
    await expect(general).toHaveValue(both, { timeout: 5_000 });
    await general.press("ControlOrMeta+Enter");
    await expect(page.locator("#reviewConversation")).toContainText("Draft from the old version", {
      timeout: 5_000,
    });
    await expect.poll(() =>
      page.evaluate(
        () => Object.keys(localStorage).filter((k) => k.startsWith("crit-draft-")).length
      )
    ).toBe(0);
  });

  test("submitting comment clears the draft", async ({ page }) => {
    await loadReview(page, token);

    const gutter = page.locator(".line-gutter").first();
    await gutter.click();

    const textarea = page.locator(".comment-form textarea");
    await expect(textarea).toBeVisible({ timeout: 5_000 });
    await textarea.fill("Will be submitted");

    // Wait for draft to save
    await expect(async () => {
      const count = await page.evaluate(
        () =>
          Object.keys(localStorage).filter((k) => k.startsWith("crit-draft-"))
            .length
      );
      expect(count).toBe(1);
    }).toPass({ timeout: 3_000 });

    // Submit the comment
    await page.locator('.comment-form button:has-text("Comment")').click();
    await waitForCommentCard(page, "Will be submitted");

    // Draft should be cleared
    const draftCount = await page.evaluate(
      () =>
        Object.keys(localStorage).filter((k) => k.startsWith("crit-draft-"))
          .length
    );
    expect(draftCount).toBe(0);
  });

  test("a disconnected submit keeps the draft and can be retried after reconnect", async ({
    page,
  }) => {
    const pageErrors: Error[] = [];
    page.on("pageerror", (error) => pageErrors.push(error));

    await loadReview(page, token);
    await page.locator(".line-gutter").first().click();

    const textarea = page.locator(".comment-form textarea");
    const submit = page.locator('.comment-form button:has-text("Comment")');
    await textarea.fill("Keep this comment through a disconnect");

    await expect(async () => {
      const count = await page.evaluate(
        () => Object.keys(localStorage).filter((key) => key.startsWith("crit-draft-")).length
      );
      expect(count).toBe(1);
    }).toPass({ timeout: 3_000 });

    await page.evaluate(() => (window as any).liveSocket.disconnect());
    await expect(page.locator("#document-renderer")).toHaveAttribute(
      "data-connection-state",
      "disconnected"
    );

    await submit.click();

    await expect(page.locator(".mini-toast").last()).toContainText(
      "couldn't confirm whether your change was saved",
      { timeout: 12_000 }
    );
    await expect(textarea).toHaveValue("Keep this comment through a disconnect");
    await expect(submit).toBeEnabled();
    expect(pageErrors).toEqual([]);

    const draftCount = await page.evaluate(
      () => Object.keys(localStorage).filter((key) => key.startsWith("crit-draft-")).length
    );
    expect(draftCount).toBe(1);

    await page.evaluate(() => (window as any).liveSocket.connect());
    await expect(page.locator("#document-renderer")).toHaveAttribute(
      "data-connection-state",
      "connected",
      { timeout: 12_000 }
    );
    const draftCountAfterReconnect = await page.evaluate(
      () => Object.keys(localStorage).filter((key) => key.startsWith("crit-draft-")).length
    );
    expect(draftCountAfterReconnect).toBe(1);

    await submit.click();
    await waitForCommentCard(page, "Keep this comment through a disconnect");
    expect(pageErrors).toEqual([]);
  });

  test("cancelling comment form preserves the draft for later restoration", async ({ page }) => {
    await loadReview(page, token);

    const gutter = page.locator(".line-gutter").first();
    await gutter.click();

    const textarea = page.locator(".comment-form textarea");
    await expect(textarea).toBeVisible({ timeout: 5_000 });
    await textarea.fill("Will be cancelled but saved");

    // Wait for draft to save
    await expect(async () => {
      const count = await page.evaluate(
        () =>
          Object.keys(localStorage).filter((k) => k.startsWith("crit-draft-"))
            .length
      );
      expect(count).toBe(1);
    }).toPass({ timeout: 3_000 });

    // Cancel via Escape — non-empty draft prompts confirm; accept to discard
    page.once("dialog", (dialog) => dialog.accept());
    await textarea.press("Escape");
    await expect(page.locator(".comment-form")).not.toBeVisible();

    // Draft should still exist in localStorage (cancel preserves draft for restoration)
    const draftCount = await page.evaluate(
      () =>
        Object.keys(localStorage).filter((k) => k.startsWith("crit-draft-"))
          .length
    );
    expect(draftCount).toBe(1);

    // Reopen the form on the same line — draft should be restored
    await gutter.click();
    const restoredTextarea = page.locator(".comment-form textarea");
    await expect(restoredTextarea).toBeVisible({ timeout: 5_000 });
    await expect(restoredTextarea).toHaveValue("Will be cancelled but saved");
  });

  test("stale drafts older than 24 hours are discarded", async ({ page }) => {
    // Inject a stale draft before loading the page
    await page.addInitScript(
      (reviewToken) => {
        localStorage.setItem(
          `crit-draft-${reviewToken}-1-1`,
          JSON.stringify({
            body: "Old stale draft",
            savedAt: Date.now() - 25 * 60 * 60 * 1000, // 25 hours ago
            startLine: 1,
            endLine: 1,
            filePath: null,
          })
        );
      },
      token
    );

    await loadReview(page, token);

    // Comment form should NOT be open (stale draft discarded)
    // Give it a moment to ensure the renderer has finished restoring any drafts
    await page.waitForSelector("#document-renderer .line-block", {
      timeout: 15_000,
    });

    // The stale draft should have been removed
    const draftCount = await page.evaluate(
      () =>
        Object.keys(localStorage).filter((k) => k.startsWith("crit-draft-"))
          .length
    );
    expect(draftCount).toBe(0);
  });
});
