import { test, expect } from "@playwright/test";
import {
  BASE_URL,
  bearer,
  createReviewAs,
  seedOrg,
  seedOrgMember,
  seedResponse,
  seedServiceAccount,
  seedUser,
} from "./helpers";

// GET /api/reviews/:token/status: what an agent polls to learn that someone
// responded. Plain poll with an ETag; same access rules as /comments.

const FILES = [{ path: "plan.md", content: "# Plan\n\nStep one\nStep two\n" }];

test.describe("status endpoint", () => {
  test("reports the round and the latest response", async ({ request }) => {
    const owner = await seedUser(request, "Owner");
    const reviewer = await seedUser(request, "Sam");
    const review = await createReviewAs(request, owner.token, { files: FILES });
    const url = `${BASE_URL}/api/reviews/${review.token}/status`;

    const empty = await (await request.get(url)).json();
    expect(empty).toMatchObject({ latest_response: null, responses_in_round: [] });
    const round = empty.review_round;

    await seedResponse(request, review.token, { userId: reviewer.user_id, state: "commented" });
    await seedResponse(request, review.token, { userId: reviewer.user_id, state: "approved", body: "ok" });

    const status = await (await request.get(url)).json();
    expect(status.review_round).toBe(round);
    expect(status.latest_response).toMatchObject({
      state: "approved",
      round,
      author: "Sam",
      author_type: "user",
      is_review_owner: false,
      // A review without an org: only its owner counts.
      author_is_org_member: false,
    });
    expect(status.responses_in_round.map((r: any) => [r.author, r.state])).toEqual([
      ["Sam", "commented"],
      ["Sam", "approved"],
    ]);

    // The creator's own (commented) response is flagged, so a waiting CLI can skip it.
    await seedResponse(request, review.token, { userId: owner.user_id, state: "commented" });
    const withOwner = await (await request.get(url)).json();
    expect(withOwner.latest_response).toMatchObject({
      author: "Owner",
      is_review_owner: true,
      author_is_org_member: true,
    });
  });

  test("author_is_org_member tells the org's verdicts from an outsider's", async ({ request }) => {
    const admin = await seedUser(request, "Org Admin");
    const org = await seedOrg(request, admin.user_id);
    const member = await seedUser(request, "Mia Member");
    await seedOrgMember(request, org.slug, member.user_id);
    const outsider = await seedUser(request, "Otto Outsider");
    const sa = await seedServiceAccount(request, org.slug);
    // Public, so the outsider can read and respond.
    const review = await createReviewAs(request, sa.token, { files: FILES, visibility: "public" });

    await seedResponse(request, review.token, { userId: member.user_id, state: "approved" });
    await seedResponse(request, review.token, { userId: outsider.user_id, state: "changes_requested" });
    await seedResponse(request, review.token, { serviceAccountId: sa.service_account_id, state: "commented" });

    const status = await (await request.get(`${BASE_URL}/api/reviews/${review.token}/status`)).json();
    expect(status.responses_in_round.map((r: any) => [r.author, r.author_is_org_member])).toEqual([
      ["Mia Member", true],
      ["Otto Outsider", false],
      [`${sa.name}[bot]`, true],
    ]);
    const responses = await (await request.get(`${BASE_URL}/api/reviews/${review.token}/responses`)).json();
    expect(responses.map((r: any) => r.author_is_org_member)).toEqual([true, false, true]);
  });

  test("sends an ETag and answers 304 until something changes", async ({ request }) => {
    const owner = await seedUser(request, "Owner");
    const reviewer = await seedUser(request, "Eve");
    const review = await createReviewAs(request, owner.token, { files: FILES });
    const url = `${BASE_URL}/api/reviews/${review.token}/status`;

    const first = await request.get(url);
    expect(first.status()).toBe(200);
    expect(first.headers()["cache-control"]).toContain("no-store");
    const etag = first.headers()["etag"];
    expect(etag).toMatch(/^"[^"]+"$/);

    const same = await request.get(url, { headers: { "If-None-Match": etag } });
    expect(same.status()).toBe(304);
    expect(same.headers()["etag"]).toBe(etag);

    await seedResponse(request, review.token, { userId: reviewer.user_id, state: "changes_requested" });

    const changed = await request.get(url, { headers: { "If-None-Match": etag } });
    expect(changed.status()).toBe(200);
    expect(changed.headers()["etag"]).not.toBe(etag);
    expect((await changed.json()).latest_response.state).toBe("changes_requested");
  });

  test("access matches /comments for every kind of caller", async ({ request }) => {
    const admin = await seedUser(request, "Org Admin");
    const org = await seedOrg(request, admin.user_id);
    const member = await seedUser(request, "Member");
    await seedOrgMember(request, org.slug, member.user_id);
    const outsider = await seedUser(request, "Outsider");
    const otherOrg = await seedOrg(request, outsider.user_id);
    const saSameOrg = await seedServiceAccount(request, org.slug);
    const saOtherOrg = await seedServiceAccount(request, otherOrg.slug);

    const personalUnlisted = await createReviewAs(request, outsider.token, { files: FILES });
    const personalPublic = await createReviewAs(request, outsider.token, { files: FILES, visibility: "public" });
    const orgInternal = await createReviewAs(request, admin.token, {
      files: FILES,
      org: org.slug,
      visibility: "organization",
    });
    const orgPublic = await createReviewAs(request, admin.token, { files: FILES, org: org.slug, visibility: "public" });

    const callers: Record<string, Record<string, string>> = {
      anonymous: {},
      member: bearer(member.token),
      outsider: bearer(outsider.token),
      "service account (same org)": bearer(saSameOrg.token),
      "service account (other org)": bearer(saOtherOrg.token),
    };

    // [review, caller] → expected status. Service accounts reach only their own org.
    const expected: Array<[string, typeof orgInternal, Record<string, number>]> = [
      [
        "personal unlisted",
        personalUnlisted,
        { anonymous: 200, member: 200, outsider: 200, "service account (same org)": 404, "service account (other org)": 404 },
      ],
      [
        "personal public",
        personalPublic,
        { anonymous: 200, member: 200, outsider: 200, "service account (same org)": 404, "service account (other org)": 404 },
      ],
      [
        "org internal",
        orgInternal,
        { anonymous: 404, member: 200, outsider: 404, "service account (same org)": 200, "service account (other org)": 404 },
      ],
      [
        "org public",
        orgPublic,
        { anonymous: 200, member: 200, outsider: 200, "service account (same org)": 200, "service account (other org)": 404 },
      ],
    ];

    for (const [label, review, byCaller] of expected) {
      for (const [caller, headers] of Object.entries(callers)) {
        const status = (await request.get(`${BASE_URL}/api/reviews/${review.token}/status`, { headers })).status();
        const comments = (await request.get(`${BASE_URL}/api/reviews/${review.token}/comments`, { headers })).status();
        expect(status, `${label} / ${caller}: status`).toBe(byCaller[caller]);
        expect(comments, `${label} / ${caller}: /comments`).toBe(status);
      }
    }
  });
});
