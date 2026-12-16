import { test, expect, type APIRequestContext } from "@playwright/test";
import { createHmac } from "node:crypto";
import { createServer, type IncomingHttpHeaders, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import {
  createReviewAs,
  loginAs,
  runWebhookJobs,
  seedOrg,
  seedResponse,
  seedServiceAccount,
  seedUser,
  setAllowPrivateHosts,
  setWebhookDns,
  setWebhookFailingSince,
  uniq,
  webhookDeliveries,
  type WebhookDeliveryRow,
} from "./helpers";

// Webhooks: a service account's URL gets a signed POST when someone responds
// on a review it created. The e2e server runs the `webhooks` Oban queue for
// real and resolves DNS through Crit.Webhooks.Resolver.Stub
// (WEBHOOK_DNS_STUB in playwright.config.ts: hook.test → 127.0.0.1).
//
// The server starts with WEBHOOK_ALLOW_PRIVATE_HOSTS=true so it may reach
// this spec's receiver on 127.0.0.1. The SSRF test switches the flag off for
// its duration (POST /api/test/seed-webhook-config) to check the hosted
// behaviour, then on again for the self-host opt-out. Tests run serially
// (workers: 1), so the server-wide switch can't leak into another test.
// The describe-level serial mode keeps that true if workers go up.

type Reply = { status: number; location?: string };
type Recorded = { path: string; headers: IncomingHttpHeaders; body: string };

/** A local receiver: records every request; each path answers from a queue of replies (last one repeats). */
class Receiver {
  requests: Recorded[] = [];
  private replies = new Map<string, Reply[]>();
  private server!: Server;
  port = 0;

  async start() {
    this.server = createServer((req, res) => {
      let body = "";
      req.on("data", (chunk) => (body += chunk));
      req.on("end", () => {
        const path = req.url ?? "/";
        this.requests.push({ path, headers: req.headers, body });
        const queue = this.replies.get(path) ?? [{ status: 200 }];
        const reply = queue.length > 1 ? queue.shift()! : queue[0];
        const headers: Record<string, string> = {};
        if (reply.location) headers.location = reply.location;
        res.writeHead(reply.status, headers);
        res.end("ok");
      });
    });
    await new Promise<void>((resolve) => this.server.listen(0, "127.0.0.1", resolve));
    this.port = (this.server.address() as AddressInfo).port;
  }

  stop() {
    return new Promise<void>((resolve) => this.server.close(() => resolve()));
  }

  /** A fresh path on hook.test, answering `replies` in order. */
  url(replies: Reply[] = [{ status: 200 }], host = "hook.test") {
    const path = `/${uniq("hook")}`;
    this.replies.set(path, replies);
    return { url: `http://${host}:${this.port}${path}`, path };
  }

  at(path: string) {
    return this.requests.filter((r) => r.path === path);
  }
}

function verify(secret: string, r: Recorded) {
  const ts = r.headers["x-crit-timestamp"] as string;
  const expected = "sha256=" + createHmac("sha256", secret).update(`${ts}.${r.body}`).digest("hex");
  return r.headers["x-crit-signature-256"] === expected;
}

const FILES = [{ path: "plan.md", content: "# Plan\n\nStep one\nStep two\n" }];

let receiver: Receiver;

test.beforeAll(async () => {
  receiver = new Receiver();
  await receiver.start();
});

test.afterAll(async () => {
  await receiver.stop();
});

/** An org, an admin, a reviewer, and a service account with its webhook at `url`. */
async function setup(request: APIRequestContext, url: string) {
  const admin = await seedUser(request, "Org Admin");
  const org = await seedOrg(request, admin.user_id);
  const reviewer = await seedUser(request, "Rhea Reviewer");
  const sa = await seedServiceAccount(request, org.slug, { webhookUrl: url });
  expect(sa.webhook_secret).toMatch(/^whsec_/);
  const review = await createReviewAs(request, sa.token, { files: FILES, visibility: "unlisted" });
  return { admin, org, reviewer, sa, review };
}

async function pollDelivery(
  request: APIRequestContext,
  saId: string,
  match: (d: WebhookDeliveryRow) => boolean
) {
  let found: WebhookDeliveryRow | undefined;
  await expect
    .poll(async () => {
      found = (await webhookDeliveries(request, saId)).deliveries.find(match);
      return !!found;
    })
    .toBe(true);
  return found!;
}

test.describe("webhooks", () => {
  // One server-wide config switch and one receiver port: never in parallel.
  test.describe.configure({ mode: "serial" });

  test("a submitted response sends a signed response.submitted delivery", async ({ page, request }) => {
    const { url, path } = receiver.url();
    const { admin, org, reviewer, sa, review } = await setup(request, url);

    const { response, comments } = await seedResponse(request, review.token, {
      userId: reviewer.user_id,
      state: "approved",
      body: "Ship it",
      comments: [{ body: "one nit", file: "plan.md", start_line: 3 }],
    });

    await expect.poll(() => receiver.at(path).length).toBe(1);
    const [req] = receiver.at(path);
    expect(req.headers["x-crit-event"]).toBe("response.submitted");
    expect(req.headers["content-type"]).toContain("application/json");
    expect(verify(sa.webhook_secret!, req)).toBe(true);
    expect(verify("whsec_wrong", req)).toBe(false);

    const payload = JSON.parse(req.body);
    expect(payload).toMatchObject({
      event: "response.submitted",
      delivery_id: req.headers["x-crit-delivery"],
      review: { token: review.token, review_round: response!.review_round },
      // Rhea isn't in the service account's org.
      response: { id: response!.id, state: "approved", author: "Rhea Reviewer", author_is_org_member: false },
    });
    expect(payload.review.url).toContain(`/r/${review.token}`);
    expect(Math.abs(Number(req.headers["x-crit-timestamp"]) - Date.now() / 1000)).toBeLessThan(300);
    expect(comments).toHaveLength(1);

    const delivery = await pollDelivery(request, sa.service_account_id, (d) => d.status === "delivered");
    expect(delivery).toMatchObject({ event: "response.submitted", attempts: 1, last_status_code: 200 });

    // The admin's delivery log.
    await loginAs(page, admin.user_id);
    await page.goto(`/orgs/${org.slug}/service-accounts/${sa.service_account_id}`);
    await expect(page.locator(`#delivery-${delivery.id} [data-status="delivered"]`)).toBeVisible();
  });

  test("the service account's own response sends nothing", async ({ request }) => {
    const { url, path } = receiver.url();
    const { reviewer, sa, review } = await setup(request, url);

    await seedResponse(request, review.token, { serviceAccountId: sa.service_account_id, state: "commented" });
    // A later response from a person does arrive; by then the bot's own
    // would have too.
    await seedResponse(request, review.token, { userId: reviewer.user_id, state: "commented" });
    await expect.poll(() => receiver.at(path).length).toBe(1);
    expect(JSON.parse(receiver.at(path)[0].body).response.author).toBe("Rhea Reviewer");
  });

  test("a 5xx is retried with the same delivery id", async ({ request }) => {
    const { url, path } = receiver.url([{ status: 503 }, { status: 200 }]);
    const { reviewer, sa, review } = await setup(request, url);

    await seedResponse(request, review.token, { userId: reviewer.user_id, state: "changes_requested" });
    const failed = await pollDelivery(request, sa.service_account_id, (d) => d.attempts === 1);
    expect(failed).toMatchObject({ status: "pending", last_status_code: 503 });

    // Skip the 1-minute backoff.
    await runWebhookJobs(request);
    await expect.poll(() => receiver.at(path).length).toBe(2);
    const [first, second] = receiver.at(path);
    expect(second.headers["x-crit-delivery"]).toBe(first.headers["x-crit-delivery"]);
    expect(verify(sa.webhook_secret!, second)).toBe(true);

    const done = await pollDelivery(request, sa.service_account_id, (d) => d.status === "delivered");
    expect(done).toMatchObject({ id: failed.id, attempts: 2, last_status_code: 200 });
  });

  test("a 4xx other than 408/429 is discarded, not retried", async ({ request }) => {
    const { url, path } = receiver.url([{ status: 410 }]);
    const { reviewer, sa, review } = await setup(request, url);

    await seedResponse(request, review.token, { userId: reviewer.user_id, state: "approved" });
    const failed = await pollDelivery(request, sa.service_account_id, (d) => d.status === "failed");
    expect(failed).toMatchObject({ attempts: 1, last_status_code: 410 });

    // Nothing left to retry: making due jobs run now sends nothing more.
    // (A ping to another receiver path is the sync point.)
    await runWebhookJobs(request);
    const sync = receiver.url();
    const other = await setup(request, sync.url);
    await seedResponse(request, other.review.token, { userId: other.reviewer.user_id, state: "commented" });
    await expect.poll(() => receiver.at(sync.path).length).toBe(1);
    expect(receiver.at(path)).toHaveLength(1);
    expect((await webhookDeliveries(request, sa.service_account_id)).deliveries[0]).toMatchObject({
      status: "failed",
      attempts: 1,
    });
  });

  test("a redirect is not followed; it counts as a failed attempt", async ({ request }) => {
    const target = receiver.url();
    const { url, path } = receiver.url([{ status: 302, location: target.url }]);
    const { reviewer, sa, review } = await setup(request, url);

    await seedResponse(request, review.token, { userId: reviewer.user_id, state: "approved" });
    // The attempt is recorded only after the response came back, so a
    // followed redirect would already have reached the target.
    const attempt = await pollDelivery(request, sa.service_account_id, (d) => d.attempts === 1);
    expect(attempt).toMatchObject({ status: "pending", last_status_code: 302 });
    expect(receiver.at(path)).toHaveLength(1);
    expect(receiver.at(target.path)).toHaveLength(0);
  });

  test("days of failures disable the webhook; the admin sees a banner and can turn it back on", async ({
    page,
    request,
  }) => {
    const { url, path } = receiver.url([{ status: 500 }]);
    const { admin, org, reviewer, sa, review } = await setup(request, url);

    // The first attempt fails. Then pretend the outage started three days
    // ago (instead of waiting) and let the retry fail too: only a continuous
    // run of failures turns the webhook off.
    await seedResponse(request, review.token, { userId: reviewer.user_id, state: "approved" });
    await pollDelivery(request, sa.service_account_id, (d) => d.attempts >= 1);
    await setWebhookFailingSince(request, sa.service_account_id, 3);
    await runWebhookJobs(request);

    await expect
      .poll(async () => (await webhookDeliveries(request, sa.service_account_id)).webhook_disabled_at)
      .not.toBeNull();
    const delivery = await pollDelivery(request, sa.service_account_id, (d) => d.status === "failed");
    expect(delivery.last_error).toBe("webhook disabled");

    // A disabled webhook gets no new deliveries.
    await seedResponse(request, review.token, { userId: reviewer.user_id, state: "commented" });
    expect((await webhookDeliveries(request, sa.service_account_id)).deliveries).toHaveLength(1);

    await loginAs(page, admin.user_id);
    await page.goto(`/orgs/${org.slug}/service-accounts`);
    await expect(page.locator(`#service-account-${sa.service_account_id}`)).toContainText("Webhook disabled");
    await page.goto(`/orgs/${org.slug}/service-accounts/${sa.service_account_id}`);
    await expect(page.locator("#webhook-disabled-banner")).toBeVisible();

    // Saving the URL again turns it back on.
    await page.locator("#save-webhook").click();
    await expect(page.locator("#webhook-disabled-banner")).toHaveCount(0);
    expect((await webhookDeliveries(request, sa.service_account_id)).webhook_disabled_at).toBeNull();
    expect(receiver.at(path).length).toBeGreaterThanOrEqual(1);
  });

  test("redeliver sends a finished delivery again with the same id", async ({ page, request }) => {
    const { url, path } = receiver.url();
    const { admin, org, reviewer, sa, review } = await setup(request, url);

    await seedResponse(request, review.token, { userId: reviewer.user_id, state: "approved" });
    const delivery = await pollDelivery(request, sa.service_account_id, (d) => d.status === "delivered");

    await loginAs(page, admin.user_id);
    await page.goto(`/orgs/${org.slug}/service-accounts/${sa.service_account_id}`);
    await page.locator(`#redeliver-${delivery.id}`).click();
    await expect(page.getByText("Delivery queued again.")).toBeVisible();

    await expect.poll(() => receiver.at(path).length).toBe(2);
    const [first, second] = receiver.at(path);
    expect(second.headers["x-crit-delivery"]).toBe(delivery.id);
    expect(second.body).toBe(first.body);
    expect(verify(sa.webhook_secret!, second)).toBe(true);
    await pollDelivery(request, sa.service_account_id, (d) => d.id === delivery.id && d.status === "delivered");
  });

  test("'Send test event' sends a signed ping", async ({ page, request }) => {
    const { url, path } = receiver.url();
    const { admin, org, sa } = await setup(request, url);

    await loginAs(page, admin.user_id);
    await page.goto(`/orgs/${org.slug}/service-accounts/${sa.service_account_id}`);
    await page.locator("#send-test-event").click();

    await expect.poll(() => receiver.at(path).length).toBe(1);
    const [req] = receiver.at(path);
    expect(req.headers["x-crit-event"]).toBe("ping");
    expect(verify(sa.webhook_secret!, req)).toBe(true);
    expect(JSON.parse(req.body)).toMatchObject({ event: "ping", delivery_id: req.headers["x-crit-delivery"] });

    const delivery = await pollDelivery(request, sa.service_account_id, (d) => d.event === "ping");
    await expect
      .poll(async () => (await webhookDeliveries(request, sa.service_account_id)).deliveries[0].status)
      .toBe("delivered");
    await page.reload();
    await expect(page.locator(`#delivery-${delivery.id} [data-status="delivered"]`)).toBeVisible();
  });

  test("the SSRF guard refuses private addresses on save; WEBHOOK_ALLOW_PRIVATE_HOSTS opts in", async ({
    page,
    request,
  }) => {
    const admin = await seedUser(request, "Org Admin");
    const org = await seedOrg(request, admin.user_id);
    const sa = await seedServiceAccount(request, org.slug);
    await loginAs(page, admin.user_id);
    await page.goto(`/orgs/${org.slug}/service-accounts/${sa.service_account_id}`);

    const input = page.locator('#webhook-form input[name="webhook[webhook_url]"]');
    const save = async (url: string) => {
      await input.fill(url);
      await page.locator("#save-webhook").click();
    };
    const refused = async (url: string, message: RegExp) => {
      await save(url);
      await expect(page.locator("#webhook-form"), url).toContainText(message);
      expect((await webhookDeliveries(request, sa.service_account_id)).deliveries).toHaveLength(0);
      await expect(page.locator("#rotate-webhook-secret")).toHaveCount(0);
    };

    // The e2e server starts with the flag on (playwright.config.ts).
    await setAllowPrivateHosts(request, false);
    try {
      // Hosted defaults: https only, public addresses only.
      await refused(`http://example.com/hook`, /must be an https URL/);
      await refused("https://127.0.0.1/hook", /private or reserved address/);
      await refused("https://hook.test/hook", /private or reserved address/); // resolves to 127.0.0.1
      await refused("https://10.1.2.3/hook", /private or reserved address/);
      await refused("https://192.168.1.10/hook", /private or reserved address/);
      await refused("https://169.254.10.1/hook", /private or reserved address/); // link-local
      await refused("https://169.254.169.254/latest/meta-data", /private or reserved address/);
      await refused("https://[::1]/hook", /private or reserved address/);
      await refused("https://[fd00::1]/hook", /private or reserved address/);
      await refused("https://2130706433/hook", /dotted IPv4/);
    } finally {
      await setAllowPrivateHosts(request, true);
    }

    // Self-host opt-out (WEBHOOK_ALLOW_PRIVATE_HOSTS=true): private and
    // loopback allowed, http too; cloud metadata stays refused.
    await refused("http://169.254.169.254/latest/meta-data", /private or reserved address/);
    await save(`http://127.0.0.1:${receiver.port}/opt-in`);
    await expect(page.locator("#webhook-secret-value")).toHaveText(/whsec_/);
    await expect(page.locator("#rotate-webhook-secret")).toBeVisible();
  });

  test("DNS rebinding: a host that resolves to the metadata address at send time is refused", async ({ request }) => {
    // rebind.test answers a public address once (the save-time check), then
    // the metadata address. Reset it: the stub keeps its state per server.
    await setWebhookDns(request, "rebind.test", [["93.184.216.34"], ["169.254.169.254"]]);
    const { url, path } = receiver.url([{ status: 200 }], "rebind.test");
    const { reviewer, sa, review } = await setup(request, url);

    await seedResponse(request, review.token, { userId: reviewer.user_id, state: "approved" });
    const attempt = await pollDelivery(request, sa.service_account_id, (d) => d.attempts === 1);
    expect(attempt.status).toBe("pending");
    expect(attempt.last_error).toMatch(/^refused: URL resolves to a private or reserved address/);
    expect(attempt.last_status_code).toBeNull();
    expect(receiver.at(path)).toHaveLength(0);
  });
});
