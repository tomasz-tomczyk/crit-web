defmodule Crit.Webhooks.DeliverWorkerTest do
  @moduledoc """
  Sending a webhook delivery: headers and signature, the pinned address,
  how each response maps to done, retry or discard, and auto-disable.
  Requests go to a `Req.Test` stub (`config :crit, :webhook_req_options`).
  """

  # async: false: one test toggles :webhook_allow_private_hosts.
  use Crit.DataCase, async: false
  use Oban.Testing, repo: Crit.Repo

  import Ecto.Query

  import Crit.AccountsFixtures
  import Crit.OrganizationsFixtures
  import Crit.ServiceAccountsFixtures

  alias Crit.{Repo, ServiceAccount, ServiceAccounts, WebhookDelivery, Webhooks}
  alias Crit.Webhooks.DeliverWorker
  alias Crit.Webhooks.Resolver.Stub

  setup do
    owner = oauth_user_fixture()
    org = organization_fixture(owner)
    sa = service_account_fixture(org)
    host = "hooks-#{System.unique_integer([:positive])}.example.com"
    Stub.put(host, [["93.184.216.34"]])

    {:ok, sa, secret} =
      ServiceAccounts.update_webhook(org_admin_scope(org), sa, %{
        "webhook_url" => "https://#{host}/crit?team=1"
      })

    {:ok, delivery} = Webhooks.send_test_event(org_admin_scope(org), sa)

    %{org: org, sa: sa, secret: secret, host: host, delivery: delivery}
  end

  # The stub answers `status` and reports each request to the test.
  defp respond(status, extra \\ fn conn -> conn end) do
    test = self()

    Req.Test.stub(Crit.Webhooks, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:webhook_request, conn, body})
      conn |> extra.() |> Plug.Conn.send_resp(status, "ok")
    end)
  end

  defp run(delivery, attempt \\ 1),
    do: perform_job(DeliverWorker, %{delivery_id: delivery.id}, attempt: attempt)

  defp reload(%WebhookDelivery{id: id}), do: Repo.get!(WebhookDelivery, id)
  defp reload(%ServiceAccount{id: id}), do: Repo.get!(ServiceAccount, id)

  defp header(conn, name), do: Plug.Conn.get_req_header(conn, name)

  # Makes `delivery` look like it failed an attempt `ago_seconds` ago.
  defp failed_attempt_ago(%WebhookDelivery{id: id}, ago_seconds) do
    at = DateTime.utc_now() |> DateTime.add(-ago_seconds) |> DateTime.truncate(:second)

    from(d in WebhookDelivery, where: d.id == ^id)
    |> Repo.update_all(set: [last_error: "HTTP 500", updated_at: at])
  end

  defp jobs_for(%WebhookDelivery{id: id}) do
    worker = inspect(DeliverWorker)

    Repo.all(
      from j in Oban.Job,
        where: j.worker == ^worker and fragment("?->>'delivery_id'", j.args) == ^id,
        select: j.state
    )
  end

  defp as_response_event(%WebhookDelivery{} = delivery) do
    delivery |> Ecto.Changeset.change(event: "response.submitted") |> Repo.update!()
  end

  describe "a successful delivery" do
    test "posts the stored payload, signed over timestamp.body", ctx do
      respond(204)
      assert :ok = run(ctx.delivery)

      assert_received {:webhook_request, conn, body}
      assert conn.method == "POST"
      assert conn.request_path == "/crit"
      assert conn.query_string == "team=1"
      assert header(conn, "content-type") == ["application/json"]
      assert header(conn, "x-crit-event") == ["ping"]
      assert header(conn, "x-crit-delivery") == [ctx.delivery.id]

      [timestamp] = header(conn, "x-crit-timestamp")
      assert_in_delta String.to_integer(timestamp), System.system_time(:second), 5

      [signature] = header(conn, "x-crit-signature-256")
      assert signature == Webhooks.sign(ctx.secret, String.to_integer(timestamp), body)

      assert %{"event" => "ping", "delivery_id" => id} = Jason.decode!(body)
      assert id == ctx.delivery.id
    end

    test "connects to the checked address and sends the hostname as Host", ctx do
      respond(200)
      assert :ok = run(ctx.delivery)

      assert_received {:webhook_request, conn, _body}
      assert conn.host == "93.184.216.34"
      assert header(conn, "host") == [ctx.host]
    end

    test "marks the row delivered and clears the failure clock", ctx do
      ctx.sa
      |> Ecto.Changeset.change(webhook_failing_since: ~U[2026-01-01 00:00:00Z])
      |> Repo.update!()

      respond(200)
      assert :ok = run(ctx.delivery, 3)

      delivery = reload(ctx.delivery)
      assert delivery.status == :delivered
      assert delivery.attempts == 3
      assert delivery.last_status_code == 200
      assert delivery.last_error == nil
      assert %DateTime{} = delivery.delivered_at
      assert reload(ctx.sa).webhook_failing_since == nil
    end

    test "stops reading a large response body and still succeeds", ctx do
      Req.Test.stub(Crit.Webhooks, fn conn ->
        Plug.Conn.send_resp(conn, 200, :binary.copy("x", 1_000_000))
      end)

      assert :ok = run(ctx.delivery)
      assert reload(ctx.delivery).status == :delivered
    end

    test "the job args hold only the delivery id", ctx do
      assert [job] = all_enqueued(worker: DeliverWorker)
      assert job.args == %{"delivery_id" => ctx.delivery.id}
      refute inspect(job.args) =~ ctx.secret
    end
  end

  describe "failures" do
    test "a 5xx is retried and the row stays pending", ctx do
      respond(503)
      assert {:error, "HTTP 503"} = run(ctx.delivery)

      delivery = reload(ctx.delivery)
      assert delivery.status == :pending
      assert delivery.attempts == 1
      assert delivery.last_status_code == 503
    end

    test "a 5xx on the last attempt marks the row failed", ctx do
      respond(500)
      assert {:error, "HTTP 500"} = run(ctx.delivery, 8)
      assert reload(ctx.delivery).status == :failed
    end

    test "a 4xx is discarded without retry", ctx do
      respond(404)
      assert {:cancel, "HTTP 404"} = run(ctx.delivery)

      delivery = reload(ctx.delivery)
      assert delivery.status == :failed
      assert delivery.last_status_code == 404
    end

    for status <- [408, 429] do
      test "a #{status} is retried", ctx do
        respond(unquote(status))
        assert {:error, _} = run(ctx.delivery)
        assert reload(ctx.delivery).status == :pending
      end
    end

    test "a redirect, even to a private address, is not followed and counts as a failure",
         ctx do
      respond(302, &Plug.Conn.put_resp_header(&1, "location", "http://169.254.169.254/"))

      assert {:error, "redirect not followed"} = run(ctx.delivery)
      assert_received {:webhook_request, _conn, _body}
      refute_received {:webhook_request, _conn, _body}

      delivery = reload(ctx.delivery)
      assert delivery.status == :pending
      assert delivery.last_status_code == 302
    end

    test "a transport error is retried", ctx do
      Req.Test.stub(Crit.Webhooks, &Req.Test.transport_error(&1, :econnrefused))
      assert {:error, "connection refused"} = run(ctx.delivery)
      assert reload(ctx.delivery).last_error == "connection refused"
    end

    test "DNS rebinding: a host that now resolves to a private address is refused at send",
         ctx do
      Stub.put(ctx.host, [["10.0.0.7"]])
      respond(200)

      assert {:error, "refused: URL resolves to a private or reserved address"} =
               run(ctx.delivery)

      refute_received {:webhook_request, _conn, _body}
      assert reload(ctx.delivery).status == :pending
    end

    test "a removed webhook URL fails the delivery without retry", ctx do
      {:ok, _sa, nil} =
        ServiceAccounts.update_webhook(org_admin_scope(ctx.org), ctx.sa, %{"webhook_url" => ""})

      assert {:cancel, "no webhook URL"} = run(ctx.delivery)
      assert reload(ctx.delivery).status == :failed
    end

    test "a delivery that is no longer pending is skipped", ctx do
      ctx.delivery |> Ecto.Changeset.change(status: :delivered) |> Repo.update!()
      respond(200)

      assert :ok = run(ctx.delivery)
      refute_received {:webhook_request, _conn, _body}
    end
  end

  describe "a disabled webhook" do
    setup ctx do
      ctx.sa
      |> Ecto.Changeset.change(webhook_disabled_at: DateTime.utc_now(:second))
      |> Repo.update!()

      respond(200)
      :ok
    end

    test "sends no response.submitted delivery and doesn't count it as a failure", ctx do
      delivery = as_response_event(ctx.delivery)

      assert {:cancel, "webhook disabled"} = run(delivery)
      refute_received {:webhook_request, _conn, _body}
      assert reload(delivery).status == :failed
      assert reload(ctx.sa).webhook_failing_since == nil
    end

    test "still sends a test event", ctx do
      assert :ok = run(ctx.delivery)
      assert_received {:webhook_request, _conn, _body}
    end
  end

  describe "a crash on the last attempt" do
    test "marks the row failed", ctx do
      Req.Test.stub(Crit.Webhooks, fn _conn -> raise "receiver stub crashed" end)

      assert_raise RuntimeError, fn -> run(ctx.delivery, 8) end
      assert reload(ctx.delivery).status == :failed
      assert reload(ctx.delivery).last_error =~ "crashed"
    end

    test "on an earlier attempt leaves it pending for the retry", ctx do
      Req.Test.stub(Crit.Webhooks, fn _conn -> raise "receiver stub crashed" end)

      assert_raise RuntimeError, fn -> run(ctx.delivery, 3) end
      assert reload(ctx.delivery).status == :pending
    end
  end

  describe "auto-disable" do
    test "the first failure starts the clock; nothing is disabled yet", ctx do
      respond(500)
      run(ctx.delivery)

      sa = reload(ctx.sa)
      assert %DateTime{} = sa.webhook_failing_since
      assert sa.webhook_disabled_at == nil
    end

    @tag :capture_log
    test "a failure after 3 days of failures disables the webhook and fails pending deliveries",
         ctx do
      four_days_ago = DateTime.utc_now() |> DateTime.add(-4, :day) |> DateTime.truncate(:second)

      ctx.sa
      |> Ecto.Changeset.change(webhook_failing_since: four_days_ago)
      |> Repo.update!()

      # The outage is still going: the last failure was an hour ago.
      failed_attempt_ago(ctx.delivery, 3600)

      {:ok, other} = Webhooks.send_test_event(org_admin_scope(ctx.org), ctx.sa)

      respond(500)
      run(ctx.delivery)

      assert %DateTime{} = reload(ctx.sa).webhook_disabled_at
      assert reload(other).status == :failed
      assert reload(other).last_error == "webhook disabled"
      # Its retry job is cancelled, so it can be redelivered at once.
      assert jobs_for(other) == ["cancelled"]

      # Its job then does nothing.
      assert :ok = run(other)
      assert_received {:webhook_request, _conn, _body}
      refute_received {:webhook_request, _conn, _body}
    end

    test "a failure long after the previous one starts the clock again", ctx do
      four_days_ago = DateTime.utc_now() |> DateTime.add(-4, :day) |> DateTime.truncate(:second)

      ctx.sa
      |> Ecto.Changeset.change(webhook_failing_since: four_days_ago)
      |> Repo.update!()

      # Deliveries worked for the last two days (no failure since).
      failed_attempt_ago(ctx.delivery, 2 * 86_400)

      respond(500)
      run(ctx.delivery)

      sa = reload(ctx.sa)
      assert sa.webhook_disabled_at == nil
      assert DateTime.diff(DateTime.utc_now(), sa.webhook_failing_since) < 60
    end

    test "failures within 3 days don't disable the webhook", ctx do
      two_days_ago = DateTime.utc_now() |> DateTime.add(-2, :day) |> DateTime.truncate(:second)

      ctx.sa
      |> Ecto.Changeset.change(webhook_failing_since: two_days_ago)
      |> Repo.update!()

      respond(500)
      run(ctx.delivery)

      assert reload(ctx.sa).webhook_disabled_at == nil
    end

    test "saving the URL again re-enables the webhook and resets the clock", ctx do
      ctx.sa
      |> Ecto.Changeset.change(
        webhook_disabled_at: ~U[2026-01-01 00:00:00Z],
        webhook_failing_since: ~U[2025-12-28 00:00:00Z]
      )
      |> Repo.update!()

      {:ok, sa, nil} =
        ServiceAccounts.update_webhook(org_admin_scope(ctx.org), reload(ctx.sa), %{
          "webhook_url" => "https://#{ctx.host}/crit"
        })

      assert sa.webhook_disabled_at == nil
      assert sa.webhook_failing_since == nil
    end
  end

  describe "WEBHOOK_ALLOW_PRIVATE_HOSTS" do
    setup do
      previous = Application.get_env(:crit, :webhook_allow_private_hosts)
      Application.put_env(:crit, :webhook_allow_private_hosts, true)

      on_exit(fn ->
        if previous == nil,
          do: Application.delete_env(:crit, :webhook_allow_private_hosts),
          else: Application.put_env(:crit, :webhook_allow_private_hosts, previous)
      end)
    end

    test "delivers to a loopback receiver over http", ctx do
      {:ok, sa, _secret} =
        ServiceAccounts.update_webhook(org_admin_scope(ctx.org), ctx.sa, %{
          "webhook_url" => "http://127.0.0.1:4100/hook"
        })

      {:ok, delivery} = Webhooks.send_test_event(org_admin_scope(ctx.org), sa)
      respond(200)

      assert :ok = run(delivery)
      assert_received {:webhook_request, conn, _body}
      assert conn.host == "127.0.0.1"
      assert conn.port == 4100
      assert header(conn, "host") == ["127.0.0.1:4100"]
    end
  end

  describe "backoff/1" do
    test "spreads 8 attempts over about a day" do
      waits = for attempt <- 1..7, do: DeliverWorker.backoff(%Oban.Job{attempt: attempt})

      assert waits == Enum.sort(waits)
      assert hd(waits) in 60..66
      total = Enum.sum(waits)
      assert total > 22 * 3600 and total < 26 * 3600
    end
  end
end
