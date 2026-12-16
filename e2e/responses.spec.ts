import { test, expect, type Page } from "@playwright/test";
import {
  BASE_URL,
  bearer,
  createReviewAs,
  expectHistoryItem,
  loadReview,
  loginAs,
  openCommentsPanel,
  reviewNotifications,
  seedResponse,
  seedUser,
  setNotificationsEnabled,
  submitResponseViaUI,
  updateReviewAs,
  waitForCommentCard,
} from "./helpers";

// Responses: a verdict on one review round (commented / approved /
// changes_requested), like a GitHub PR review. Signed-in people and service
// accounts respond; the review's creator may only comment.

const FILES = [{ path: "plan.md", content: "# Plan\n\nStep one\nStep two\nStep three\n" }];

/** Opens a new-comment form on the first markdown line. */
async function openCommentForm(page: Page) {
  await page.locator(".line-gutter").first().click();
  const form = page.locator(".comment-form");
  await expect(form.locator("textarea")).toBeVisible();
  return form;
}

test.describe("responses", () => {
  test("'Add single comment' posts at once as a commented response", async ({ page, request }) => {
    const owner = await seedUser(request, "Owner");
    const reviewer = await seedUser(request, "Rita Reviewer");
    const review = await createReviewAs(request, owner.token, { files: FILES });

    await loginAs(page, reviewer.user_id);
    await loadReview(page, review.token);
    const form = await openCommentForm(page);
    await form.locator("textarea").fill("Single shot");
    await form.getByRole("button", { name: "Add single comment" }).click();

    await waitForCommentCard(page, "Single shot");
    const card = page.locator(".comment-card").filter({ hasText: "Single shot" });
    await expect(card.locator(".crit-pending-badge")).toHaveCount(0);
    await expect(page.locator("#responsePendingCount")).toBeHidden();

    const panel = await openCommentsPanel(page);
    const item = panel.locator("#responseHistory .crit-response-item");
    await expect(item).toHaveCount(1);
    await expect(item).toHaveClass(/crit-response-item--commented/);
    await expectHistoryItem(item, { author: "Rita Reviewer", verb: "commented" });

    // Everyone sees it, and it belongs to the response.
    const responses = await (await request.get(`${BASE_URL}/api/reviews/${review.token}/responses`)).json();
    expect(responses).toHaveLength(1);
    const comments = await (await request.get(`${BASE_URL}/api/reviews/${review.token}/comments`)).json();
    const comment = comments.find((c: any) => c.body === "Single shot");
    expect(comment).toMatchObject({ pending: false, response_id: responses[0].id });
    expect(responses[0]).toMatchObject({ state: "commented", author: "Rita Reviewer", comment_ids: [comment.id] });
  });

  test("each of the three states shows in the response history", async ({ page, request }) => {
    const owner = await seedUser(request, "Owner");
    const ana = await seedUser(request, "Ana");
    const ben = await seedUser(request, "Ben");
    const cy = await seedUser(request, "Cy");
    const review = await createReviewAs(request, owner.token, { files: FILES });

    await seedResponse(request, review.token, { userId: ana.user_id, state: "approved", body: "LGTM" });
    await seedResponse(request, review.token, { userId: ben.user_id, state: "commented" });

    // The third one through the page's dialog.
    await loginAs(page, cy.user_id);
    await loadReview(page, review.token);
    await submitResponseViaUI(page, "Request changes", "Step two is wrong");

    const panel = await openCommentsPanel(page);
    const history = panel.locator("#responseHistory");
    await expect(history.locator(".crit-response-history-count")).toHaveText("3");
    await expectHistoryItem(history.locator(".crit-response-item--changes_requested"), {
      author: "Cy",
      verb: "requested changes",
    });
    await expect(history.locator(".crit-response-item--changes_requested .crit-response-body")).toHaveText(
      "Step two is wrong"
    );
    await expectHistoryItem(history.locator(".crit-response-item--approved"), { author: "Ana", verb: "approved" });
    await expectHistoryItem(history.locator(".crit-response-item--commented"), { author: "Ben", verb: "commented" });
    // Newest first.
    await expect(history.locator(".crit-response-item").first()).toHaveClass(/--changes_requested/);
  });

  test("the review's creator can only send a commented response", async ({ page, request }) => {
    const owner = await seedUser(request, "Owner");
    const review = await createReviewAs(request, owner.token, { files: FILES });

    await loginAs(page, owner.user_id);
    await loadReview(page, review.token);
    const finish = page.locator("#finishBtn");
    await expect(finish).toHaveAttribute("title", "Finish as Comment");

    // Nothing pending, no summary: the main half opens the dialog with the error.
    await finish.click();
    const dialog = page.locator("#responseDialog");
    await expect(dialog).toBeVisible();
    const error = dialog.locator("#responseError");
    await expect(error).toHaveText("Nothing to send yet. Write a summary or add comments first.");
    const summary = dialog.locator("#responseSummary");
    await expect(summary).toBeFocused();
    await expect(summary).toHaveAttribute("aria-invalid", "true");
    await expect(summary).toHaveAttribute("aria-describedby", "responseError");

    // Approve and Request changes are disabled, with the reason.
    await expect(dialog.locator('input[value="approved"]')).toBeDisabled();
    await expect(dialog.locator('input[value="changes_requested"]')).toBeDisabled();
    await expect(dialog.locator('input[value="commented"]')).toBeChecked();
    const note = dialog.locator("#responseCreator");
    await expect(note).toHaveText("You created this review, so you can only comment.");
    await expect(dialog.locator("fieldset")).toHaveAttribute("aria-describedby", "responseCreator");

    // A on a disabled row only flashes the reason.
    await dialog.locator('input[value="commented"]').focus();
    await page.keyboard.press("a");
    await expect(note).toHaveClass(/is-flash/);
    await expect(dialog.locator('input[value="commented"]')).toBeChecked();

    await dialog.locator("[data-response-close]").click();
    await expect(dialog).toBeHidden();
    await expect(page.locator("#responseToggle")).toBeFocused();
    await expect(page.locator("#responseToggle")).toHaveAttribute("aria-expanded", "false");

    for (const state of ["approved", "changes_requested"]) {
      const res = await request.post(`${BASE_URL}/api/reviews/${review.token}/responses`, {
        data: { state },
        headers: bearer(owner.token),
      });
      expect(res.status(), state).toBe(403);
    }
    const ok = await request.post(`${BASE_URL}/api/reviews/${review.token}/responses`, {
      data: { state: "commented", body: "addressed" },
      headers: bearer(owner.token),
    });
    expect(ok.status()).toBe(201);
  });

  test("one click on Finish review approves when nothing is pending", async ({ page, request }) => {
    const owner = await seedUser(request, "Owner");
    const reviewer = await seedUser(request, "Quinn");
    const review = await createReviewAs(request, owner.token, { files: FILES });

    await loginAs(page, reviewer.user_id);
    await loadReview(page, review.token);
    const finish = page.locator("#finishBtn");
    await expect(finish).toHaveAttribute("title", "Finish as Approve");
    await expect(page.locator("#responsePendingCount")).toBeHidden();
    await expect(finish.locator(".crit-sr-only")).toHaveCount(0);
    await expect(page.locator("#responseToggle")).toHaveAttribute("aria-label", "Choose a verdict");

    await finish.click();
    await expect(page.locator("#responseDialog")).toBeHidden();
    await expect(page.locator("#critStatus")).toHaveText("Review finished: Approve.");

    const panel = await openCommentsPanel(page);
    await expectHistoryItem(panel.locator("#responseHistory .crit-response-item--approved"), {
      author: "Quinn",
      verb: "approved",
    });
    const responses = await (await request.get(`${BASE_URL}/api/reviews/${review.token}/responses`)).json();
    expect(responses).toMatchObject([{ state: "approved", author: "Quinn", body: null }]);
  });

  test("with drafts the main half sends Comment and publishes them", async ({ page, request }) => {
    const owner = await seedUser(request, "Owner");
    const reviewer = await seedUser(request, "Pia");
    const review = await createReviewAs(request, owner.token, { files: FILES });

    await loginAs(page, reviewer.user_id);
    await loadReview(page, review.token);
    const form = await openCommentForm(page);
    await form.locator("textarea").fill("A draft note");
    await form.locator("[data-response-primary]").click();
    await waitForCommentCard(page, "A draft note");

    const finish = page.locator("#finishBtn");
    await expect(page.locator("#responsePendingCount")).toHaveText("1");
    await expect(finish).toHaveAttribute("title", "Finish as Comment");
    await expect(finish.locator(".crit-sr-only")).toHaveText(", 1 pending comment");

    await finish.click();
    await expect(page.locator(".crit-pending-badge")).toHaveCount(0);
    await expect(page.locator("#responsePendingCount")).toBeHidden();
    await expect(finish).toHaveAttribute("title", "Finish as Approve");

    const responses = await (await request.get(`${BASE_URL}/api/reviews/${review.token}/responses`)).json();
    expect(responses).toMatchObject([{ state: "commented", author: "Pia" }]);
    expect(responses[0].comment_ids).toHaveLength(1);
  });

  test("the caret opens the dialog; A/R/C pick a verdict and Cmd/Ctrl+Enter finishes", async ({ page, request }) => {
    const owner = await seedUser(request, "Owner");
    const reviewer = await seedUser(request, "Kai");
    const review = await createReviewAs(request, owner.token, { files: FILES });

    await loginAs(page, reviewer.user_id);
    await loadReview(page, review.token);
    const toggle = page.locator("#responseToggle");
    await toggle.click();
    const dialog = page.locator("#responseDialog");
    await expect(dialog).toBeVisible();
    await expect(toggle).toHaveAttribute("aria-expanded", "true");
    await expect(dialog.locator("#responseDialogHeading")).toHaveText("Finish review");

    // Nothing pending: Approve is preselected and focused.
    const radio = (state: string) => dialog.locator(`input[name="state"][value="${state}"]`);
    await expect(radio("approved")).toBeChecked();
    await expect(radio("approved")).toBeFocused();

    await page.keyboard.press("r");
    await expect(radio("changes_requested")).toBeChecked();
    await expect(radio("changes_requested")).toBeFocused();
    await page.keyboard.press("c");
    await expect(radio("commented")).toBeChecked();
    await page.keyboard.press("a");
    await expect(radio("approved")).toBeChecked();
    await page.keyboard.press("c");

    // Comment with nothing pending and no summary can't be sent.
    await page.keyboard.press("ControlOrMeta+Enter");
    const error = dialog.locator("#responseError");
    await expect(error).toBeVisible();
    const summary = dialog.locator("#responseSummary");
    await expect(summary).toHaveAttribute("aria-invalid", "true");

    // Letters typed in the summary don't change the verdict; typing clears the error.
    await summary.pressSequentially("Read it all");
    await expect(error).toBeHidden();
    await expect(summary).not.toHaveAttribute("aria-invalid", "true");
    await expect(radio("commented")).toBeChecked();

    // Escape keeps the draft; reopening keeps the pick and the text.
    await page.keyboard.press("Escape");
    await expect(dialog).toBeHidden();
    await expect(toggle).toBeFocused();
    await expect(toggle).toHaveAttribute("aria-expanded", "false");
    await toggle.click();
    await expect(radio("commented")).toBeChecked();
    await expect(summary).toHaveValue("Read it all");

    await summary.focus();
    await page.keyboard.press("ControlOrMeta+Enter");
    await expect(dialog).toBeHidden();

    const panel = await openCommentsPanel(page);
    const item = panel.locator("#responseHistory .crit-response-item--commented");
    await expectHistoryItem(item, { author: "Kai", verb: "commented" });
    await expect(item.locator(".crit-response-body")).toHaveText("Read it all");

    // After finishing, the dialog starts fresh.
    await toggle.click();
    await expect(summary).toHaveValue("");
    await expect(radio("approved")).toBeChecked();
  });

  test("an anonymous viewer can comment but can't respond", async ({ page, request }) => {
    const owner = await seedUser(request, "Owner");
    const review = await createReviewAs(request, owner.token, { files: FILES });

    await loadReview(page, review.token);
    await expect(page.locator("#responseControl")).toHaveCount(0);
    const form = await openCommentForm(page);
    await expect(form.getByRole("button", { name: "Add single comment" })).toHaveCount(0);
    await expect(form.getByRole("button", { name: "Start a response" })).toHaveCount(0);
    await expect(form.getByRole("button", { name: "Comment", exact: true })).toBeVisible();

    const res = await request.post(`${BASE_URL}/api/reviews/${review.token}/responses`, {
      data: { state: "approved" },
    });
    expect(res.status()).toBe(401);
  });

  test("a new round keeps older responses in their own round", async ({ page, request }) => {
    const owner = await seedUser(request, "Owner");
    const reviewer = await seedUser(request, "Rex");
    const review = await createReviewAs(request, owner.token, { files: FILES });

    const first = await seedResponse(request, review.token, { userId: reviewer.user_id, state: "changes_requested" });
    await updateReviewAs(request, owner.token, review.token, review.deleteToken, [
      { path: "plan.md", content: "# Plan\n\nStep one\nStep two, fixed\nStep three\n" },
    ]);
    const second = await seedResponse(request, review.token, { userId: reviewer.user_id, state: "approved" });
    expect(second.response!.review_round).toBe(first.response!.review_round + 1);

    const responses = await (await request.get(`${BASE_URL}/api/reviews/${review.token}/responses`)).json();
    expect(responses.map((r: any) => [r.state, r.review_round])).toEqual([
      ["changes_requested", first.response!.review_round],
      ["approved", second.response!.review_round],
    ]);

    const status = await (await request.get(`${BASE_URL}/api/reviews/${review.token}/status`)).json();
    expect(status.review_round).toBe(second.response!.review_round);
    expect(status.responses_in_round.map((r: any) => r.state)).toEqual(["approved"]);

    await loadReview(page, review.token);
    const panel = await openCommentsPanel(page);
    const items = panel.locator("#responseHistory .crit-response-item");
    await expect(items).toHaveCount(2);
    // The history names the round from round 1 on (crit's wording).
    const round = (n: number) => (n >= 1 ? `round ${n}` : null);
    await expectHistoryItem(items.nth(0), {
      author: "Rex",
      verb: "approved",
      round: round(second.response!.review_round),
    });
    await expectHistoryItem(items.nth(1), {
      author: "Rex",
      verb: "requested changes",
      round: round(first.response!.review_round),
    });
  });

  test("submitting a response sends one batched notification; drafts send none", async ({ page, request }) => {
    const previous = await setNotificationsEnabled(request, true);
    try {
      const owner = await seedUser(request, "Owner");
      const reviewer = await seedUser(request, "Nora");
      const review = await createReviewAs(request, owner.token, { files: FILES });

      await loginAs(page, reviewer.user_id);
      await loadReview(page, review.token);
      for (const [i, body] of ["Draft one", "Draft two"].entries()) {
        await page.locator(".line-gutter").nth(i + 1).click();
        const form = page.locator(".comment-form");
        await form.locator("textarea").fill(body);
        await form.locator("[data-response-primary]").click();
        await waitForCommentCard(page, body);
      }
      await expect(page.locator("#responsePendingCount")).toHaveText("2");
      expect(await reviewNotifications(request, review.token)).toEqual([]);

      await submitResponseViaUI(page, "Approve", "Two notes");
      await expect(page.locator(".crit-pending-badge")).toHaveCount(0);

      const comments = await (await request.get(`${BASE_URL}/api/reviews/${review.token}/comments`)).json();
      const ids = comments.map((c: any) => c.id).sort();
      expect(ids).toHaveLength(2);

      await expect
        .poll(async () => {
          const batches = await reviewNotifications(request, review.token);
          return batches.map((b) => ({ to: b.recipient_user_id, ids: [...b.comment_ids].sort() }));
        })
        .toEqual([{ to: owner.user_id, ids }]);
    } finally {
      await setNotificationsEnabled(request, previous);
    }
  });
});
