import { test, expect, type APIRequestContext } from "@playwright/test";
import { request as httpRequest } from "node:http";
import {
  BASE_URL,
  ALL_SA_SCOPES,
  bearer,
  createReviewAs,
  expireToken,
  loadReview,
  loginAs,
  revokeToken,
  seedOrg,
  seedOrgMember,
  seedResponse,
  seedServiceAccount,
  seedUser,
  uniq,
  waitForCommentCard,
} from "./helpers";

// Service accounts: org-owned agents with scoped crit_sa_ tokens.
//
// This suite runs against the hosted e2e server. A bad service token is a 401
// on self-hosted too; that path is covered by ExUnit
// (test/crit_web/controllers/service_account_auth_modes_test.exs) and by the
// crit CLI suite's --selfhosted run.

const FILES = [{ path: "plan.md", content: "# Plan\n\nStep one\nStep two\nStep three\n" }];

async function adminWithOrg(request: APIRequestContext) {
  const admin = await seedUser(request, "Org Admin");
  const org = await seedOrg(request, admin.user_id, "Agents Org");
  return { admin, org };
}

test.describe("service accounts", () => {
  test("admin creates an account and a token; the plaintext shows once", async ({ page, request }) => {
    const { admin, org } = await adminWithOrg(request);
    const name = uniq("release");

    await loginAs(page, admin.user_id);
    await page.goto(`/orgs/${org.slug}/service-accounts`);

    await page.getByPlaceholder("Name (e.g. release-bot)").fill(name);
    await page.locator("#create-service-account").click();
    await expect(page).toHaveURL(new RegExp(`/orgs/${org.slug}/service-accounts/[0-9a-f-]{36}$`));
    await expect(page.locator("#service-account-name")).toContainText(name);

    // A new account opens the token form. Access is two radio groups.
    await page.getByPlaceholder("e.g. ci-runner").fill("ci");
    const form = page.locator("#token-form");
    await form.getByRole("group", { name: "Reviews" }).getByRole("radio", { name: "Read", exact: true }).check();
    await form.getByRole("group", { name: "Comments" }).getByRole("radio", { name: "None" }).check();
    await expect(page.locator("#token-access-preview")).toContainText("This token can read reviews.");
    await expect(page.locator("#token-access-scopes")).toHaveText("reviews:read");
    await page.locator('select[name="token[expiry]"]').selectOption("30");
    await page.locator("#create-token").click();

    const reveal = page.locator("#token-reveal-value");
    await expect(reveal).toHaveText(/^\s*crit_sa_\S+\s*$/);
    const plaintext = (await reveal.textContent())!.trim();

    // The revealed token works.
    const who = await request.get(`${BASE_URL}/api/auth/whoami`, { headers: bearer(plaintext) });
    expect(who.status()).toBe(200);
    expect(await who.json()).toMatchObject({ type: "service_account", name, org: { slug: org.slug } });

    await expect(page.locator("#tokens-list")).toContainText("ci");
    await expect(page.locator("#tokens-list")).toContainText("Reviews: read.");
    await expect(page.locator("#service-account-access")).toContainText("it can read reviews.");

    // Gone after a reload: never stored, never rendered again.
    await page.reload();
    await expect(page.locator("#tokens-list")).toContainText("ci");
    await expect(page.locator("#token-reveal")).toHaveCount(0);
    expect(await page.content()).not.toContain(plaintext);
  });

  test("an org member who is not an admin is sent back to the members page", async ({ page, request }) => {
    const { org } = await adminWithOrg(request);
    const member = await seedUser(request, "Plain Member");
    await seedOrgMember(request, org.slug, member.user_id, "member");

    await loginAs(page, member.user_id);
    await page.goto(`/orgs/${org.slug}/service-accounts`);

    await expect(page).toHaveURL(new RegExp(`/orgs/${org.slug}/members$`));
    await expect(page.getByText("Admin access required.")).toBeVisible();
    await expect(page.locator("#service-account-form")).toHaveCount(0);
  });

  test("each scope works on its own endpoints and is refused (403) everywhere else", async ({ request }) => {
    const { org } = await adminWithOrg(request);
    // One account, one token per scope, so ownership never gets in the way.
    const sa = await seedServiceAccount(request, org.slug, { scopes: ["reviews:write"] });
    const tokens: Record<string, string> = { "reviews:write": sa.token };
    for (const scope of ALL_SA_SCOPES.filter((s) => s !== "reviews:write")) {
      const t = await seedServiceAccount(request, org.slug, { serviceAccountId: sa.service_account_id, scopes: [scope] });
      tokens[scope] = t.token;
    }

    const review = await createReviewAs(request, tokens["reviews:write"], { files: FILES });
    const freshReview = () => createReviewAs(request, tokens["reviews:write"], { files: FILES });

    type Call = { name: string; scope: string; ok: number; run: (token: string) => Promise<number> };
    const calls: Call[] = [
      {
        name: "GET document",
        scope: "reviews:read",
        ok: 200,
        run: async (t) => (await request.get(`${BASE_URL}/api/reviews/${review.token}/document`, { headers: bearer(t) })).status(),
      },
      {
        name: "GET status",
        scope: "reviews:read",
        ok: 200,
        run: async (t) => (await request.get(`${BASE_URL}/api/reviews/${review.token}/status`, { headers: bearer(t) })).status(),
      },
      {
        name: "GET /api/reviews",
        scope: "reviews:read",
        ok: 200,
        run: async (t) => (await request.get(`${BASE_URL}/api/reviews`, { headers: bearer(t) })).status(),
      },
      {
        name: "GET comments",
        scope: "comments:read",
        ok: 200,
        run: async (t) => (await request.get(`${BASE_URL}/api/reviews/${review.token}/comments`, { headers: bearer(t) })).status(),
      },
      {
        name: "GET responses",
        scope: "comments:read",
        ok: 200,
        run: async (t) => (await request.get(`${BASE_URL}/api/reviews/${review.token}/responses`, { headers: bearer(t) })).status(),
      },
      {
        name: "GET export comments",
        scope: "comments:read",
        ok: 200,
        run: async (t) => (await request.get(`${BASE_URL}/api/export/${review.token}/comments`, { headers: bearer(t) })).status(),
      },
      {
        name: "POST /api/reviews",
        scope: "reviews:write",
        ok: 201,
        run: async (t) =>
          (await request.post(`${BASE_URL}/api/reviews`, { data: { files: FILES }, headers: bearer(t) })).status(),
      },
      {
        name: "PUT /api/reviews/:token",
        scope: "reviews:write",
        ok: 200,
        run: async (t) =>
          (
            await request.put(`${BASE_URL}/api/reviews/${review.token}`, {
              data: { delete_token: review.deleteToken, files: FILES },
              headers: bearer(t),
            })
          ).status(),
      },
      {
        name: "DELETE /api/reviews",
        scope: "reviews:delete",
        ok: 204,
        run: async (t) => {
          const victim = await freshReview();
          return (
            await request.delete(`${BASE_URL}/api/reviews`, { data: { delete_token: victim.deleteToken }, headers: bearer(t) })
          ).status();
        },
      },
      {
        name: "POST responses",
        scope: "comments:write",
        ok: 201,
        run: async (t) =>
          (
            await request.post(`${BASE_URL}/api/reviews/${review.token}/responses`, {
              data: { state: "commented", body: "addressed" },
              headers: bearer(t),
            })
          ).status(),
      },
    ];

    for (const [scope, token] of Object.entries(tokens)) {
      for (const call of calls) {
        const expected = call.scope === scope ? call.ok : 403;
        expect(await call.run(token), `${scope} token → ${call.name}`).toBe(expected);
      }
      // The review export needs reviews:read and comments:read together.
      const exportStatus = (
        await request.get(`${BASE_URL}/api/export/${review.token}/review`, { headers: bearer(token) })
      ).status();
      expect(exportStatus, `${scope} token → GET export review`).toBe(403);
    }

    const both = await seedServiceAccount(request, org.slug, {
      serviceAccountId: sa.service_account_id,
      scopes: ["reviews:read", "comments:read"],
    });
    const exportBoth = await request.get(`${BASE_URL}/api/export/${review.token}/review`, { headers: bearer(both.token) });
    expect(exportBoth.status()).toBe(200);
  });

  test("expired, revoked and malformed crit_sa_ tokens get 401, not anonymous access", async ({ request }) => {
    const { org } = await adminWithOrg(request);
    // An unlisted personal review: anonymous callers may read it, so a 200
    // here would mean the bad token fell back to anonymous.
    const owner = await seedUser(request, "Owner");
    const review = await createReviewAs(request, owner.token, { files: FILES });
    const docUrl = `${BASE_URL}/api/reviews/${review.token}/document`;
    expect((await request.get(docUrl)).status()).toBe(200);

    const expired = await seedServiceAccount(request, org.slug);
    await expireToken(request, expired.token_id);

    const pastDated = await seedServiceAccount(request, org.slug, { expires: "2020-01-01" });

    const revoked = await seedServiceAccount(request, org.slug);
    await revokeToken(request, revoked.token_id);

    const cases: Array<[string, string]> = [
      ["expired", expired.token],
      ["expired at creation", pastDated.token],
      ["revoked", revoked.token],
      ["malformed", "crit_sa_not-a-real-token"],
      ["bare prefix", "crit_sa_"],
    ];

    for (const [label, token] of cases) {
      for (const url of [docUrl, `${BASE_URL}/api/auth/whoami`, `${BASE_URL}/api/reviews`]) {
        const res = await request.get(url, { headers: bearer(token) });
        expect(res.status(), `${label} token → ${url}`).toBe(401);
      }
    }
  });

  test("the Authorization header: any case of Bearer works; two headers or a bad crit_sa_ under any scheme get 401", async ({
    request,
  }) => {
    const { org } = await adminWithOrg(request);
    const sa = await seedServiceAccount(request, org.slug);
    const whoami = `${BASE_URL}/api/auth/whoami`;

    expect((await request.get(whoami, { headers: { Authorization: `bearer ${sa.token}` } })).status()).toBe(200);
    expect((await request.get(whoami, { headers: { Authorization: `BEARER ${sa.token}` } })).status()).toBe(200);

    // A bad service token under another scheme is still a service token.
    const docAnon = await createReviewAs(request, (await seedUser(request, "Owner")).token, { files: FILES });
    const doc = `${BASE_URL}/api/reviews/${docAnon.token}/document`;
    expect((await request.get(doc, { headers: { Authorization: "Token crit_sa_bogus" } })).status()).toBe(401);
    expect((await request.get(doc, { headers: { Authorization: "crit_sa_bogus" } })).status()).toBe(401);

    // Two Authorization headers (Playwright merges duplicates, so use node:http).
    const status = await new Promise<number>((resolve, reject) => {
      const req = httpRequest(doc, { headers: { authorization: [`Bearer ${sa.token}`, `Bearer ${sa.token}`] } }, (res) => {
        res.resume();
        resolve(res.statusCode!);
      });
      req.on("error", reject);
      req.end();
    });
    expect(status).toBe(401);
  });

  test("a token that never expires works and says so on the admin page", async ({ page, request }) => {
    const { admin, org } = await adminWithOrg(request);
    const sa = await seedServiceAccount(request, org.slug, { expires: "never", tokenName: "forever" });
    expect(sa.expires_at).toBeNull();

    const who = await request.get(`${BASE_URL}/api/auth/whoami`, { headers: bearer(sa.token) });
    expect(who.status()).toBe(200);

    await loginAs(page, admin.user_id);
    await page.goto(`/orgs/${org.slug}/service-accounts/${sa.service_account_id}`);
    await expect(page.locator(`#tokens-list #token-${sa.token_id}`)).toContainText("Never");
    await expect(page.locator(`#token-${sa.token_id} [data-badge]`)).toHaveCount(0);
    await expect(page.locator("#fact-next-expiry")).toContainText("None of its tokens expire");
  });

  test("tokens expiring within 14 days are flagged; expired and revoked ones are marked", async ({ page, request }) => {
    const { admin, org } = await adminWithOrg(request);
    const soon = await seedServiceAccount(request, org.slug, { expires: 5, tokenName: "soon" });
    const later = await seedServiceAccount(request, org.slug, {
      serviceAccountId: soon.service_account_id,
      expires: 60,
      tokenName: "later",
    });
    const expired = await seedServiceAccount(request, org.slug, {
      serviceAccountId: soon.service_account_id,
      expires: "2020-01-01",
      tokenName: "old",
    });
    const revoked = await seedServiceAccount(request, org.slug, {
      serviceAccountId: soon.service_account_id,
      tokenName: "gone",
    });
    await revokeToken(request, revoked.token_id);

    await loginAs(page, admin.user_id);
    await page.goto(`/orgs/${org.slug}/service-accounts`);
    const expiring = page.locator("#expiring-tokens");
    await expect(expiring).toBeVisible();
    await expect(expiring.locator(`#expiring-token-${soon.token_id}`)).toBeVisible();
    await expect(expiring.locator(`#expiring-token-${later.token_id}`)).toHaveCount(0);
    await expect(expiring.locator(`#expiring-token-${expired.token_id}`)).toHaveCount(0);

    await page.goto(`/orgs/${org.slug}/service-accounts/${soon.service_account_id}`);
    await expect(page.locator(`#token-${soon.token_id} [data-badge="expiring-soon"]`)).toBeVisible();
    await expect(page.locator(`#token-${later.token_id} [data-badge]`)).toHaveCount(0);
    await expect(page.locator("#fact-next-expiry")).toContainText("soon, in 5 days");
    // Expired and revoked tokens fold away under one line.
    const dead = page.locator("#dead-tokens");
    await expect(dead.locator("summary")).toHaveText("2 revoked or expired tokens");
    await expect(dead.locator(`#token-${expired.token_id}`)).toBeHidden();
    await dead.locator("summary").click();
    await expect(page.locator(`#token-${expired.token_id} [data-badge="expired"]`)).toBeVisible();
    await expect(page.locator(`#token-${revoked.token_id} [data-badge="revoked"]`)).toBeVisible();
  });

  test("cross-org: org A's service account gets nothing from org B", async ({ request }) => {
    const { org: orgA } = await adminWithOrg(request);
    const { org: orgB } = await adminWithOrg(request);
    const saA = await seedServiceAccount(request, orgA.slug);
    const saB = await seedServiceAccount(request, orgB.slug);

    const internal = await createReviewAs(request, saB.token, { files: FILES, visibility: "organization" });
    const publicB = await createReviewAs(request, saB.token, { files: FILES, visibility: "public" });
    const h = bearer(saA.token);

    for (const review of [internal, publicB]) {
      for (const path of ["document", "comments", "responses", "status"]) {
        const res = await request.get(`${BASE_URL}/api/reviews/${review.token}/${path}`, { headers: h });
        expect(res.status(), `${review === internal ? "org" : "public"} review → ${path}`).toBe(404);
      }
      const exp = await request.get(`${BASE_URL}/api/export/${review.token}/review`, { headers: h });
      expect(exp.status()).toBe(404);

      const respond = await request.post(`${BASE_URL}/api/reviews/${review.token}/responses`, {
        data: { state: "approved" },
        headers: h,
      });
      expect(respond.status()).toBe(404);

      const update = await request.put(`${BASE_URL}/api/reviews/${review.token}`, {
        data: { delete_token: review.deleteToken, files: FILES, comments: [{ body: "hijack", scope: "review" }] },
        headers: h,
      });
      expect([403, 404]).toContain(update.status());

      const del = await request.delete(`${BASE_URL}/api/reviews`, { data: { delete_token: review.deleteToken }, headers: h });
      expect([403, 404]).toContain(del.status());
    }

    // Listing: its own org only, whatever it asks for.
    const list = await request.get(`${BASE_URL}/api/reviews`, { headers: h });
    expect(list.status()).toBe(200);
    const tokens = ((await list.json()).reviews as Array<{ token: string }>).map((r) => r.token);
    expect(tokens).not.toContain(internal.token);
    expect(tokens).not.toContain(publicB.token);

    const listB = await request.get(`${BASE_URL}/api/reviews`, { params: { org: orgB.slug }, headers: h });
    if (listB.status() === 200) {
      const bTokens = ((await listB.json()).reviews as Array<{ token: string }>).map((r) => r.token);
      expect(bTokens).not.toContain(internal.token);
    } else {
      expect([403, 404]).toContain(listB.status());
    }

    // Nothing changed in org B.
    const doc = await request.get(`${BASE_URL}/api/reviews/${internal.token}/comments`, { headers: bearer(saB.token) });
    expect(doc.status()).toBe(200);
    expect(await doc.json()).toEqual([]);
  });

  test("ownership: a service account changes only its own reviews and comments", async ({ request }) => {
    const { org } = await adminWithOrg(request);
    const reviewer = await seedUser(request, "Human Reviewer");
    await seedOrgMember(request, org.slug, reviewer.user_id);
    const mine = await seedServiceAccount(request, org.slug);
    const other = await seedServiceAccount(request, org.slug);

    // Another account's review: no update, no delete, even with its delete_token.
    const theirs = await createReviewAs(request, other.token, { files: FILES });
    const put = await request.put(`${BASE_URL}/api/reviews/${theirs.token}`, {
      data: { delete_token: theirs.deleteToken, files: FILES },
      headers: bearer(mine.token),
    });
    expect(put.status()).toBe(403);
    const del = await request.delete(`${BASE_URL}/api/reviews`, {
      data: { delete_token: theirs.deleteToken },
      headers: bearer(mine.token),
    });
    expect(del.status()).toBe(403);

    // Its own review with a human's comment on it: a re-share may not resolve,
    // rewrite or drop that comment (the "review owner resolves anything" rule
    // is for people, not service accounts).
    const own = await createReviewAs(request, mine.token, {
      files: FILES,
      comments: [{ body: "bot note", scope: "review", external_id: "bot-1" }],
    });
    const { comments } = await seedResponse(request, own.token, {
      userId: reviewer.user_id,
      state: "changes_requested",
      comments: [{ body: "human concern", file: "plan.md", start_line: 3 }],
    });
    const human = comments[0];

    const before = await (
      await request.get(`${BASE_URL}/api/reviews/${own.token}/comments`, { headers: bearer(mine.token) })
    ).json();
    const reshare = before.map((c: any) => ({
      ...c,
      file: c.file_path,
      external_id: c.external_id ?? c.id,
      resolved: true,
      body: c.id === human.id ? "rewritten by bot" : c.body,
    }));
    const upd = await request.put(`${BASE_URL}/api/reviews/${own.token}`, {
      data: { delete_token: own.deleteToken, files: FILES, comments: reshare },
      headers: bearer(mine.token),
    });
    expect([200, 403]).toContain(upd.status());

    const after: any[] = await (
      await request.get(`${BASE_URL}/api/reviews/${own.token}/comments`, { headers: bearer(mine.token) })
    ).json();
    const humanAfter = after.filter((c) => c.author_type === "user");
    expect(humanAfter).toHaveLength(1);
    expect(humanAfter[0]).toMatchObject({ body: "human concern", resolved: false, user_id: reviewer.user_id });
    // Its own comment it may resolve.
    if (upd.status() === 200) {
      expect(after.find((c) => c.body === "bot note")).toMatchObject({ resolved: true, author_type: "service_account" });
    }
  });

  test("delete_token alone is refused on a service account's review", async ({ request }) => {
    const { org } = await adminWithOrg(request);
    const member = await seedUser(request, "Member With Token");
    await seedOrgMember(request, org.slug, member.user_id);
    const sa = await seedServiceAccount(request, org.slug);
    const review = await createReviewAs(request, sa.token, { files: FILES });

    const anon = await request.delete(`${BASE_URL}/api/reviews`, { data: { delete_token: review.deleteToken } });
    expect(anon.status()).toBe(403);
    const asMember = await request.delete(`${BASE_URL}/api/reviews`, {
      data: { delete_token: review.deleteToken },
      headers: bearer(member.token),
    });
    expect(asMember.status()).toBe(403);
    const memberPut = await request.put(`${BASE_URL}/api/reviews/${review.token}`, {
      data: { delete_token: review.deleteToken, files: FILES },
      headers: bearer(member.token),
    });
    expect(memberPut.status()).toBe(403);

    const own = await request.delete(`${BASE_URL}/api/reviews`, {
      data: { delete_token: review.deleteToken },
      headers: bearer(sa.token),
    });
    expect(own.status()).toBe(204);
  });

  test("revoking a token on the admin page cuts access at once", async ({ page, request }) => {
    const { admin, org } = await adminWithOrg(request);
    const sa = await seedServiceAccount(request, org.slug, { tokenName: "to-revoke" });
    const review = await createReviewAs(request, sa.token, { files: FILES });
    const doc = () => request.get(`${BASE_URL}/api/reviews/${review.token}/document`, { headers: bearer(sa.token) });
    expect((await doc()).status()).toBe(200);

    await loginAs(page, admin.user_id);
    await page.goto(`/orgs/${org.slug}/service-accounts/${sa.service_account_id}`);
    page.once("dialog", (d) => d.accept());
    await page.locator(`#token-${sa.token_id}`).getByRole("button", { name: "Revoke" }).click();
    await expect(page.locator(`#dead-tokens #token-${sa.token_id} [data-badge="revoked"]`)).toHaveCount(1);
    await expect(page.locator(`#tokens-list #token-${sa.token_id}`)).toHaveCount(0);

    const res = await doc();
    expect(res.status()).toBe(401);
    expect(await res.json()).toEqual({ error: "token revoked" });
  });

  test("whoami shows the service account, orgs lists its one org, token management is refused", async ({ request }) => {
    const { org } = await adminWithOrg(request);
    const name = uniq("deploy");
    const sa = await seedServiceAccount(request, org.slug, { name });
    const h = bearer(sa.token);

    const who = await request.get(`${BASE_URL}/api/auth/whoami`, { headers: h });
    expect(who.status()).toBe(200);
    expect(await who.json()).toEqual({ type: "service_account", name, org: { name: org.name, slug: org.slug } });

    const orgs = await request.get(`${BASE_URL}/api/auth/orgs`, { headers: h });
    expect(orgs.status()).toBe(200);
    expect(await orgs.json()).toEqual([{ name: org.name, slug: org.slug, role: "service_account" }]);

    const revoke = await request.delete(`${BASE_URL}/api/auth/token`, { headers: h });
    expect(revoke.status()).toBe(403);
    // Still works: the 403 revoked nothing.
    expect((await request.get(`${BASE_URL}/api/auth/whoami`, { headers: h })).status()).toBe(200);
  });

  test("bot badge and [bot] name on the review page, the org lists, exports and the API", async ({ page, request }) => {
    const { admin, org } = await adminWithOrg(request);
    const name = uniq("triage");
    const sa = await seedServiceAccount(request, org.slug, { name });
    const botName = `${name}[bot]`;
    const review = await createReviewAs(request, sa.token, {
      files: FILES,
      // The payload's author name is ignored for service accounts.
      comments: [{ body: "Bot finding", file: "plan.md", start_line: 3, end_line: 3, author: "Alice" }],
    });

    // API
    const comments = await (await request.get(`${BASE_URL}/api/reviews/${review.token}/comments`, { headers: bearer(sa.token) })).json();
    expect(comments).toHaveLength(1);
    expect(comments[0]).toMatchObject({ author_display_name: botName, author_type: "service_account", user_id: null });

    // Exports
    const exportJson = await request.get(`${BASE_URL}/api/export/${review.token}/comments`, { headers: bearer(sa.token) });
    expect(JSON.stringify(await exportJson.json())).toContain(botName);
    const exportMd = await request.get(`${BASE_URL}/api/export/${review.token}/review`, { headers: bearer(sa.token) });
    expect(await exportMd.text()).toContain(botName);

    // Review page (an org member)
    await loginAs(page, admin.user_id);
    await loadReview(page, review.token);
    await waitForCommentCard(page, "Bot finding");
    const card = page.locator(".comment-card").filter({ hasText: "Bot finding" });
    // GitHub style: "@name" without [bot], an outlined "bot" label read as
    // "service account", and the full name in the title.
    const unit = card.locator(".crit-author--bot");
    await expect(unit).toHaveAttribute("title", `${botName} · service account`);
    await expect(unit.locator(".comment-author-badge")).toHaveText(`@${name}`);
    await expect(unit.locator('.crit-bot-label [aria-hidden="true"]')).toHaveText("bot");
    await expect(unit.locator(".crit-bot-label .crit-sr-only")).toHaveText("service account");
    await expect(card).not.toContainText("Alice");

    // Org review list, as a member sees it
    await page.goto(`/orgs/${org.slug}/reviews`);
    const row = page.locator(`#reviews-table a[href$="/r/${review.token}"]`);
    await expect(row).toBeVisible();
    // The label sits in the author column, after the name without [bot].
    const author = row.locator('[data-role="bot-author"]');
    await expect(author).toHaveAttribute("title", `${botName} · service account`);
    await expect(author.locator('[data-role="bot-badge"]')).toBeVisible();
    await expect(author).toContainText(name);
    await expect(author).not.toContainText("[bot]");

    // The admin page lists the account's reviews
    await page.goto(`/orgs/${org.slug}/service-accounts/${sa.service_account_id}`);
    await expect(page.locator(`#service-account-reviews a[href$="/r/${review.token}"]`)).toHaveCount(1);
  });

  test("a person can't take a display name ending in [bot]", async ({ page, request }) => {
    const owner = await seedUser(request, "Owner");
    const review = await createReviewAs(request, owner.token, { files: FILES });

    await loadReview(page, review.token);
    await page.locator("#name-pill-btn").click();
    await page.locator("#name-input").fill("Robo [BOT]");
    await page.locator("#name-input").press("Enter");
    await expect(page.locator("#name-pill-btn")).toBeVisible();
    await expect(page.locator("#name-pill-btn")).toHaveText(/Set your name/);

    // The endpoint the pill posts to refuses it too (with a valid CSRF token).
    const status = await page.evaluate(async () => {
      const csrf = document.querySelector("meta[name='csrf-token']")!.getAttribute("content")!;
      const res = await fetch("/set-name", {
        method: "POST",
        headers: { "Content-Type": "application/json", "x-csrf-token": csrf },
        body: JSON.stringify({ name: "Robo[bot]" }),
      });
      return res.status;
    });
    expect(status).toBe(422);

    // Nothing was stored.
    await page.reload();
    await expect(page.locator("#name-pill-btn")).toHaveText(/Set your name/);
  });
});
