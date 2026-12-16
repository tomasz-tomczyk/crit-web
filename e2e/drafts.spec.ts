import { test, expect, type Browser, type Page } from "@playwright/test";
import {
  BASE_URL,
  bearer,
  createReviewAs,
  expectHistoryItem,
  loadReview,
  loginAs,
  openCommentsPanel,
  seedResponse,
  seedUser,
  submitResponseViaUI,
  updateReviewAs,
  waitForCommentCard,
} from "./helpers";

// Draft comments: a signed-in reviewer's comment stays a draft, seen only by
// its author, until they submit a response, which publishes all of them.

const FILES = [{ path: "plan.md", content: "# Plan\n\nStep one\nStep two\nStep three\n" }];

async function signedInPage(browser: Browser, userId: string) {
  const context = await browser.newContext({ baseURL: BASE_URL });
  const page = await context.newPage();
  await loginAs(page, userId);
  return page;
}

async function addDraft(page: Page, body: string, line = 1) {
  await page.locator(".line-gutter").nth(line).click();
  const form = page.locator(".comment-form");
  await form.locator("textarea").fill(body);
  await form.locator("[data-response-primary]").click();
  await waitForCommentCard(page, body);
}

test.describe("draft comments", () => {
  test("drafts stay hidden from another viewer, then appear together on submit", async ({ browser, request }) => {
    const owner = await seedUser(request, "Owner");
    const author = await seedUser(request, "Dana Drafter");
    const viewer = await seedUser(request, "Vic Viewer");
    const review = await createReviewAs(request, owner.token, { files: FILES });

    const authorPage = await signedInPage(browser, author.user_id);
    const viewerPage = await signedInPage(browser, viewer.user_id);
    try {
      await loadReview(authorPage, review.token);
      await loadReview(viewerPage, review.token);

      await addDraft(authorPage, "Secret draft one", 1);
      await addDraft(authorPage, "Secret draft two", 2);
      const drafts = authorPage.locator(".comment-card").filter({ has: authorPage.locator(".crit-pending-badge") });
      await expect(drafts).toHaveCount(2);
      await expect(authorPage.locator("#responsePendingCount")).toHaveText("2");

      // The author also posts one single comment. It reaches the viewer
      // live, so the viewer's page has had every broadcast up to now; the
      // drafts stay drafts.
      await authorPage.locator(".line-gutter").nth(0).click();
      const form = authorPage.locator(".comment-form");
      await form.locator("textarea").fill("Published meanwhile");
      await form.getByRole("button", { name: "Add single comment" }).click();
      await waitForCommentCard(viewerPage, "Published meanwhile");
      await expect(authorPage.locator("#responsePendingCount")).toHaveText("2");
      await expect(viewerPage.getByText("Secret draft")).toHaveCount(0);

      // API: only the author's own token sees the drafts.
      // Drafts come back only with ?include_drafts=1, and only the author's.
      const commentsAs = async (headers: Record<string, string>, query = "") =>
        (await (await request.get(`${BASE_URL}/api/reviews/${review.token}/comments${query}`, { headers })).json()) as any[];
      expect((await commentsAs({})).map((c) => c.body)).toEqual(["Published meanwhile"]);
      expect((await commentsAs(bearer(viewer.token), "?include_drafts=1")).map((c) => c.body)).toEqual(["Published meanwhile"]);
      expect((await commentsAs(bearer(author.token))).map((c) => c.body)).toEqual(["Published meanwhile"]);
      const own = await commentsAs(bearer(author.token), "?include_drafts=1");
      expect(own.filter((c) => c.pending).map((c) => c.body).sort()).toEqual(["Secret draft one", "Secret draft two"]);

      // Exports, as the viewer and anonymously.
      for (const headers of [{}, bearer(viewer.token)]) {
        const md = await (await request.get(`${BASE_URL}/api/export/${review.token}/review`, { headers })).text();
        expect(md).toContain("Published meanwhile");
        expect(md).not.toContain("Secret draft");
        const json = await (await request.get(`${BASE_URL}/api/export/${review.token}/comments`, { headers })).text();
        expect(json).not.toContain("Secret draft");
      }

      // Submit: both drafts appear on the viewer's page at once, published.
      await submitResponseViaUI(authorPage, "Approve", "Two notes");
      await waitForCommentCard(viewerPage, "Secret draft one");
      await waitForCommentCard(viewerPage, "Secret draft two");
      await expect(viewerPage.locator(".crit-pending-badge")).toHaveCount(0);
      await expect(authorPage.locator(".crit-pending-badge")).toHaveCount(0);
      await expect(authorPage.locator("#responsePendingCount")).toBeHidden();

      const viewerPanel = await openCommentsPanel(viewerPage);
      await expectHistoryItem(viewerPanel.locator("#responseHistory .crit-response-item--approved"), {
        author: "Dana Drafter",
        verb: "approved",
      });

      const after = await commentsAs({});
      expect(after.map((c) => c.body).sort()).toEqual(["Published meanwhile", "Secret draft one", "Secret draft two"]);
      const responses = await (await request.get(`${BASE_URL}/api/reviews/${review.token}/responses`)).json();
      expect(responses.map((r: any) => r.state)).toEqual(["commented", "approved"]);
      const response = responses[1];
      const draftIds = after.filter((c) => c.body.startsWith("Secret")).map((c) => c.id).sort();
      expect([...response.comment_ids].sort()).toEqual(draftIds);
    } finally {
      await authorPage.context().close();
      await viewerPage.context().close();
    }
  });

  test("drafts carry forward to a new round and stay drafts", async ({ page, request }) => {
    const owner = await seedUser(request, "Owner");
    const author = await seedUser(request, "Carry Over");
    const review = await createReviewAs(request, owner.token, { files: FILES });

    const { comments } = await seedResponse(request, review.token, {
      userId: author.user_id,
      pending: true,
      comments: [{ body: "Draft on step two", file: "plan.md", start_line: 4 }],
    });
    const draftId = comments[0].id;

    // The owner shares a new round with a line inserted above the draft.
    await updateReviewAs(request, owner.token, review.token, review.deleteToken, [
      { path: "plan.md", content: "# Plan\n\nStep zero\nStep one\nStep two\nStep three\n" },
    ]);

    const own: any[] = await (
      await request.get(`${BASE_URL}/api/reviews/${review.token}/comments?include_drafts=1`, { headers: bearer(author.token) })
    ).json();
    const draft = own.find((c) => c.id === draftId);
    expect(draft).toMatchObject({ pending: true, body: "Draft on step two", start_line: 5 });


    // Still hidden from everyone else.
    const anon: any[] = await (await request.get(`${BASE_URL}/api/reviews/${review.token}/comments`)).json();
    expect(anon.find((c) => c.id === draftId)).toBeUndefined();
    const ownerView: any[] = await (
      await request.get(`${BASE_URL}/api/reviews/${review.token}/comments`, { headers: bearer(owner.token) })
    ).json();
    expect(ownerView.find((c) => c.id === draftId)).toBeUndefined();

    // And still a draft on the author's page.
    await loginAs(page, author.user_id);
    await loadReview(page, review.token);
    const card = page.locator(".comment-card").filter({ hasText: "Draft on step two" });
    await expect(card.locator(".crit-pending-badge")).toBeVisible();
    await expect(page.locator("#responsePendingCount")).toHaveText("1");
  });
});
