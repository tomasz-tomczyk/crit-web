defmodule CritWeb.Org.ServiceAccountsLive do
  @moduledoc """
  Org admin page for service accounts: `/orgs/:org_slug/service-accounts`
  lists them, `/orgs/:org_slug/service-accounts/:id` manages one (webhook,
  tokens, reviews, delivery log). The `:org_admin` live_session's on_mount
  guard keeps non-admins out.

  Plaintext tokens and webhook secrets live only in the `:token_reveal` and
  `:secret_reveal` assigns until dismissed: never in a stream, flash or
  broadcast.
  """

  use CritWeb, :live_view

  import CritWeb.Helpers, only: [time_ago: 1]

  alias Crit.{Organizations, ServiceAccount, ServiceAccounts, Webhooks}
  alias CritWeb.Org.ServiceAccountAccess, as: Access

  @reviews_per_page 20
  # Events that act on the account shown on the :show page. A crafted one
  # sent while the index is open has no account to act on.
  @show_events ~w(delete_service_account validate_webhook save_webhook rotate_webhook_secret
                  validate_token create_token toggle_token_form revoke_token reviews_page
                  send_test_event redeliver)
  @expiry_presets ~w(30 90 180 365)

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope
    org = scope.organization

    socket =
      socket
      |> assign(:page_title, "Service accounts - #{org.name} - Crit")
      |> assign(:noindex, true)
      |> assign(:selfhosted, Application.get_env(:crit, :selfhosted) == true)
      |> assign(:org, org)
      |> assign(:orgs, Organizations.list_user_organizations(scope))
      |> assign(:reviews_levels, Access.reviews_levels())
      |> assign(:comments_levels, Access.comments_levels())
      |> assign(:expiring_soon_days, ServiceAccounts.expiring_soon_days())
      |> assign(:service_account, nil)
      |> assign(:token_reveal, nil)
      |> assign(:secret_reveal, nil)
      # Stable row ids for browser tests.
      |> stream_configure(:service_accounts, dom_id: &"service-account-#{&1.id}")
      |> stream_configure(:tokens, dom_id: &"token-#{&1.id}")
      |> stream_configure(:dead_tokens, dom_id: &"token-#{&1.id}")
      |> stream_configure(:reviews, dom_id: &"sa-review-#{&1.id}")
      |> stream_configure(:deliveries, dom_id: &"delivery-#{&1.id}")

    {:ok, socket, layout: false}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply, apply_action(socket, socket.assigns.live_action, params)}
  end

  defp apply_action(socket, :index, _params) do
    scope = socket.assigns.current_scope
    {:ok, accounts} = ServiceAccounts.list_for_org(scope)
    {:ok, expiring} = ServiceAccounts.expiring_soon(scope)

    socket
    |> assign(:service_account, nil)
    |> assign(:token_reveal, nil)
    |> assign(:secret_reveal, nil)
    |> assign(:now, now())
    |> assign(:account_count, length(accounts))
    |> assign(:expiring_tokens, expiring)
    |> assign(:create_form, create_form())
    |> stream(:service_accounts, accounts, reset: true)
  end

  defp apply_action(socket, :show, %{"id" => id}) do
    case ServiceAccounts.get(socket.assigns.current_scope, id) do
      {:ok, service_account} ->
        socket
        |> keep_reveals_for(service_account.id)
        |> assign(:service_account, service_account)
        |> assign(:now, now())
        |> assign(:webhook_form, webhook_form(service_account))
        |> assign(:token_form, token_form())
        |> load_tokens()
        |> assign(:token_form_open, socket.assigns[:token_form_open] == true)
        |> open_token_form_when_empty()
        |> load_reviews(1)
        |> load_deliveries()

      {:error, _} ->
        socket
        |> put_flash(:error, "Service account not found.")
        |> push_navigate(to: index_path(socket))
    end
  end

  @impl true
  def handle_event(event, _params, %{assigns: %{service_account: nil}} = socket)
      when event in @show_events,
      do: {:noreply, socket}

  ## Index events

  def handle_event("validate_service_account", %{"service_account" => params}, socket) do
    form =
      %ServiceAccount{}
      |> ServiceAccount.changeset(Map.take(params, ["name"]))
      |> Map.put(:action, :validate)
      |> to_form(as: "service_account")

    {:noreply, assign(socket, :create_form, form)}
  end

  def handle_event("create_service_account", %{"service_account" => params}, socket) do
    scope = socket.assigns.current_scope

    case ServiceAccounts.create(scope, Map.take(params, ["name"])) do
      {:ok, service_account} ->
        {:noreply,
         socket
         |> put_flash(:info, "Service account created. Add a token so an agent can use it.")
         |> push_patch(to: show_path(socket, service_account))}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign(socket, :create_form, to_form(changeset, as: "service_account"))}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, "Not authorized.")}
    end
  end

  ## Show events

  def handle_event("delete_service_account", _params, socket) do
    case ServiceAccounts.delete(socket.assigns.current_scope, socket.assigns.service_account) do
      {:ok, _} ->
        {:noreply,
         socket
         |> put_flash(:info, "Service account deleted. Its tokens no longer work.")
         |> push_patch(to: index_path(socket))}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Could not delete the service account.")}
    end
  end

  def handle_event("validate_webhook", %{"webhook" => params}, socket) do
    form =
      socket.assigns.service_account
      # No DNS lookups while typing; saving runs the full check.
      |> ServiceAccount.webhook_changeset(params, resolve: false)
      |> Map.put(:action, :validate)
      |> to_form(as: "webhook")

    {:noreply, assign(socket, :webhook_form, form)}
  end

  def handle_event("save_webhook", %{"webhook" => params}, socket) do
    scope = socket.assigns.current_scope

    case ServiceAccounts.update_webhook(scope, socket.assigns.service_account, params) do
      {:ok, service_account, secret} ->
        message =
          if service_account.webhook_url, do: "Webhook saved.", else: "Webhook removed."

        {:noreply,
         socket
         |> assign(:service_account, service_account)
         |> assign(:webhook_form, webhook_form(service_account))
         |> put_secret_reveal(service_account, secret)
         |> put_flash(:info, message)}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign(socket, :webhook_form, to_form(changeset, as: "webhook"))}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, "Not authorized.")}
    end
  end

  def handle_event("rotate_webhook_secret", _params, socket) do
    scope = socket.assigns.current_scope

    case ServiceAccounts.rotate_webhook_secret(scope, socket.assigns.service_account) do
      {:ok, service_account, secret} ->
        {:noreply,
         socket
         |> assign(:service_account, service_account)
         |> put_secret_reveal(service_account, secret)
         |> put_flash(:info, "Webhook secret rotated. The old secret no longer works.")}

      {:error, :no_webhook} ->
        {:noreply, put_flash(socket, :error, "Set a webhook URL first.")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Could not rotate the secret.")}
    end
  end

  def handle_event("send_test_event", _params, socket) do
    scope = socket.assigns.current_scope

    case Webhooks.send_test_event(scope, socket.assigns.service_account) do
      {:ok, _delivery} ->
        {:noreply,
         socket
         |> load_deliveries()
         |> put_flash(:info, "Test event queued. Its result shows in the delivery log.")}

      {:error, :no_webhook} ->
        {:noreply, put_flash(socket, :error, "Set a webhook URL first.")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Could not send a test event.")}
    end
  end

  def handle_event("redeliver", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    case Webhooks.redeliver(scope, socket.assigns.service_account, id) do
      {:ok, _delivery} ->
        {:noreply,
         socket
         |> load_deliveries()
         |> put_flash(:info, "Delivery queued again.")}

      {:error, :in_progress} ->
        {:noreply, put_flash(socket, :error, "That delivery is still being retried.")}

      {:error, :disabled} ->
        {:noreply,
         put_flash(socket, :error, "The webhook is disabled. Save the URL again to turn it on.")}

      {:error, :no_webhook} ->
        {:noreply, put_flash(socket, :error, "Set a webhook URL first.")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Could not redeliver.")}
    end
  end

  def handle_event("dismiss_secret", _params, socket) do
    {:noreply, assign(socket, :secret_reveal, nil)}
  end

  def handle_event("validate_token", %{"token" => params}, socket) do
    {:noreply, assign(socket, :token_form, token_form(params))}
  end

  def handle_event("create_token", %{"token" => params}, socket) do
    scope = socket.assigns.current_scope
    service_account = socket.assigns.service_account

    with {:ok, expires_at} <- parse_expiry(params),
         {:ok, {plaintext, token}} <-
           ServiceAccounts.create_token(scope, service_account, %{
             name: params["name"] || "",
             scopes: Access.scopes(params["reviews"], params["comments"]),
             expires_at: expires_at
           }) do
      {:noreply,
       socket
       |> assign(:token_reveal, %{
         service_account_id: service_account.id,
         name: token.name,
         plaintext: plaintext
       })
       |> assign(:token_form, token_form())
       |> assign(:token_form_open, false)
       |> load_tokens()}
    else
      {:error, :invalid_expiry} ->
        {:noreply,
         assign(
           socket,
           :token_form,
           token_form(params, expires_on: {"pick a date in the future", []})
         )}

      {:error, %Ecto.Changeset{errors: errors}} ->
        {:noreply, assign(socket, :token_form, token_form(params, errors))}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Could not create the token.")}
    end
  end

  def handle_event("toggle_token_form", _params, socket) do
    {:noreply, assign(socket, :token_form_open, !socket.assigns.token_form_open)}
  end

  def handle_event("cancel_token_form", _params, socket) do
    {:noreply, socket |> assign(:token_form_open, false) |> assign(:token_form, token_form())}
  end

  def handle_event("dismiss_token", _params, socket) do
    {:noreply, assign(socket, :token_reveal, nil)}
  end

  def handle_event("revoke_token", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    case ServiceAccounts.revoke_token(scope, socket.assigns.service_account, id) do
      {:ok, _token} ->
        {:noreply,
         socket
         |> assign(:now, now())
         |> load_tokens()
         |> put_flash(:info, "Token revoked.")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Could not revoke the token.")}
    end
  end

  def handle_event("reviews_page", %{"page" => page}, socket) do
    page =
      case Integer.parse(page) do
        {n, ""} -> n
        _ -> socket.assigns.reviews_page
      end

    total_pages = max(1, ceil(socket.assigns.review_count / @reviews_per_page))
    {:noreply, load_reviews(socket, page |> max(1) |> min(total_pages))}
  end

  ## Loading

  # Live tokens are listed; revoked and expired ones fold away. The rail's
  # facts are worked out here, since streams can't be read back.
  defp load_tokens(socket) do
    {:ok, tokens} =
      ServiceAccounts.list_tokens(socket.assigns.current_scope, socket.assigns.service_account)

    now = socket.assigns.now

    {live, dead} =
      Enum.split_with(
        tokens,
        &(ServiceAccounts.token_status(&1, now) in [:active, :expiring_soon])
      )

    socket
    |> assign(:token_count, length(tokens))
    |> assign(:live_token_count, length(live))
    |> assign(:dead_token_count, length(dead))
    |> assign(:dead_tokens_label, dead_tokens_label(dead, now))
    |> assign(:access_phrases, live |> Enum.flat_map(& &1.scopes) |> Access.phrases())
    |> assign(:last_call, last_call(tokens))
    |> assign(:next_to_expire, next_to_expire(live))
    |> stream(:tokens, live, reset: true)
    |> stream(:dead_tokens, dead, reset: true)
  end

  defp open_token_form_when_empty(socket) do
    if socket.assigns.live_token_count == 0,
      do: assign(socket, :token_form_open, true),
      else: socket
  end

  defp last_call(tokens) do
    tokens
    |> Enum.filter(& &1.last_used_at)
    |> Enum.max_by(& &1.last_used_at, DateTime, fn -> nil end)
  end

  defp next_to_expire(live_tokens) do
    live_tokens
    |> Enum.filter(& &1.expires_at)
    |> Enum.min_by(& &1.expires_at, DateTime, fn -> nil end)
  end

  defp dead_tokens_label([], _now), do: nil

  defp dead_tokens_label(dead, now) do
    statuses = dead |> Enum.map(&ServiceAccounts.token_status(&1, now)) |> Enum.uniq()
    n = length(dead)
    noun = if n == 1, do: "token", else: "tokens"

    case statuses do
      [:revoked] -> "#{n} revoked #{noun}"
      [:expired] -> "#{n} expired #{noun}"
      _ -> "#{n} revoked or expired #{noun}"
    end
  end

  defp load_reviews(socket, page) do
    {:ok, {reviews, count}} =
      ServiceAccounts.list_reviews(
        socket.assigns.current_scope,
        socket.assigns.service_account,
        page: page,
        per_page: @reviews_per_page
      )

    socket
    |> assign(:reviews_page, page)
    |> assign(:review_count, count)
    |> assign(:reviews_per_page, @reviews_per_page)
    |> stream(:reviews, reviews, reset: true)
  end

  defp load_deliveries(socket) do
    {:ok, deliveries} =
      Webhooks.list_deliveries(socket.assigns.current_scope, socket.assigns.service_account)

    socket
    |> assign(:delivery_count, length(deliveries))
    |> stream(:deliveries, deliveries, reset: true)
  end

  ## Forms

  defp create_form do
    %ServiceAccount{}
    |> ServiceAccount.changeset(%{})
    |> to_form(as: "service_account")
  end

  defp webhook_form(service_account) do
    service_account
    |> ServiceAccount.webhook_changeset(%{})
    |> to_form(as: "webhook")
  end

  defp token_form(params \\ %{}, errors \\ []) do
    defaults = %{
      "name" => "",
      "reviews" => "share",
      "comments" => "write",
      "expiry" => "90",
      "expires_on" => ""
    }

    to_form(Map.merge(defaults, params), as: "token", errors: errors)
  end

  # "30" | "90" | "180" | "365" days, "never", or "custom" with an
  # `expires_on` date (the token then expires at the end of that UTC day).
  defp parse_expiry(%{"expiry" => "never"}), do: {:ok, :never}

  defp parse_expiry(%{"expiry" => days}) when days in @expiry_presets do
    {:ok, DateTime.add(now(), String.to_integer(days), :day)}
  end

  defp parse_expiry(%{"expiry" => "custom", "expires_on" => date}) when is_binary(date) do
    case Date.from_iso8601(date) do
      {:ok, date} -> {:ok, DateTime.new!(date, ~T[23:59:59], "Etc/UTC")}
      {:error, _} -> {:error, :invalid_expiry}
    end
  end

  defp parse_expiry(_), do: {:error, :invalid_expiry}

  ## Reveals

  defp put_secret_reveal(socket, _service_account, nil), do: socket

  defp put_secret_reveal(socket, service_account, secret) do
    assign(socket, :secret_reveal, %{service_account_id: service_account.id, plaintext: secret})
  end

  # A reveal belongs to one service account. Moving to another one drops it.
  defp keep_reveals_for(socket, service_account_id) do
    socket
    |> assign(:token_reveal, same_account(socket.assigns.token_reveal, service_account_id))
    |> assign(:secret_reveal, same_account(socket.assigns.secret_reveal, service_account_id))
  end

  defp same_account(%{service_account_id: id} = reveal, id), do: reveal
  defp same_account(_reveal, _id), do: nil

  ## Template helpers

  defp index_path(socket), do: ~p"/orgs/#{socket.assigns.org.slug}/service-accounts"

  defp show_path(socket, service_account),
    do: ~p"/orgs/#{socket.assigns.org.slug}/service-accounts/#{service_account.id}"

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)

  defp format_date(nil), do: "-"
  defp format_date(%DateTime{} = dt), do: Calendar.strftime(dt, "%b %-d, %Y")

  defp active_tokens_label(%ServiceAccount{tokens: tokens}, now) when is_list(tokens) do
    case Enum.count(tokens, &(ServiceAccounts.token_status(&1, now) in [:active, :expiring_soon])) do
      1 -> "1 active token"
      n -> "#{n} active tokens"
    end
  end

  defp active_tokens_label(_service_account, _now), do: "0 active tokens"

  defp min_custom_date, do: Date.utc_today() |> Date.add(1) |> Date.to_iso8601()

  defp form_scopes(form), do: Access.scopes(form[:reviews].value, form[:comments].value)

  defp count_noun(0, _one, _many), do: nil
  defp count_noun(1, one, _many), do: "1 #{one}"
  defp count_noun(n, _one, many), do: "#{n} #{many}"

  defp review_meta(review) do
    files = review.file_count || 0
    comments = review.comment_count || 0

    [
      count_noun(files, "file", "files") || "no files",
      count_noun(comments, "comment", "comments") || "no comments",
      verdict(review)
    ]
    |> Enum.join(", ")
  end

  # "approved by Bob Okafor" and the like, from the newest response on the
  # review's current round.
  defp verdict(%{latest_response: nil}), do: "waiting for review"

  defp verdict(%{latest_response: %{state: state, author_name: name}}) do
    by = if is_binary(name) and name != "", do: " by #{name}", else: ""

    case state do
      :approved -> "approved" <> by
      :changes_requested -> "changes requested" <> by
      :commented -> "commented on" <> by
    end
  end

  # Off, Delivering, Failing or Disabled, for the pill next to the Webhook
  # heading and the rail. Failing: the latest deliveries failed and crit is
  # still retrying; after `Webhooks.disable_after_days/0` it is Disabled.
  defp webhook_state(%ServiceAccount{webhook_url: nil}), do: :off
  defp webhook_state(%ServiceAccount{webhook_disabled_at: %DateTime{}}), do: :disabled
  defp webhook_state(%ServiceAccount{webhook_failing_since: %DateTime{}}), do: :failing
  defp webhook_state(%ServiceAccount{}), do: :delivering

  defp webhook_state_label(:off), do: "Off"
  defp webhook_state_label(:delivering), do: "Delivering"
  defp webhook_state_label(:failing), do: "Failing"
  defp webhook_state_label(:disabled), do: "Disabled"

  defp webhook_state_classes(:delivering), do: "text-(--crit-green) bg-(--crit-green)/12"
  defp webhook_state_classes(:failing), do: "text-(--crit-yellow) bg-(--crit-yellow)/14"
  defp webhook_state_classes(:disabled), do: "text-(--crit-red) bg-(--crit-red)/12"
  defp webhook_state_classes(:off), do: "text-(--crit-fg-muted) bg-(--crit-bg-elevated)"

  defp webhook_dot(:delivering), do: "bg-(--crit-green)"
  defp webhook_dot(:failing), do: "bg-(--crit-yellow)"
  defp webhook_dot(:disabled), do: "bg-(--crit-red)"
  defp webhook_dot(:off), do: "bg-(--crit-fg-muted)"

  defp webhook_fact(%ServiceAccount{} = sa) do
    case webhook_state(sa) do
      :disabled -> "Disabled on #{format_short_date(sa.webhook_disabled_at)}"
      :failing -> "Failing since #{format_short_date(sa.webhook_failing_since)}"
      state -> webhook_state_label(state)
    end
  end

  defp format_short_date(%DateTime{} = dt), do: Calendar.strftime(dt, "%b %-d")

  # One delivery line's time: "Today, 11:04" or "Dec 14, 16:20" (UTC).
  defp format_log_time(%DateTime{} = dt, %DateTime{} = now) do
    if DateTime.to_date(dt) == DateTime.to_date(now),
      do: Calendar.strftime(dt, "Today, %H:%M"),
      else: Calendar.strftime(dt, "%b %-d, %H:%M")
  end

  defp delivery_dot(:delivered), do: "bg-(--crit-green)"
  defp delivery_dot(:failed), do: "bg-(--crit-red)"
  defp delivery_dot(:pending), do: "bg-(--crit-yellow)"

  defp delivery_summary(delivery) do
    attempts = count_noun(delivery.attempts, "attempt", "attempts")

    case delivery.status do
      :failed ->
        Enum.join(Enum.reject([delivery.last_error || "Failed", attempts], &is_nil/1), ", ")

      :pending ->
        if attempts, do: "Retrying, #{attempts} so far", else: "Queued"

      :delivered ->
        delivered_summary(delivery)
    end
  end

  defp delivered_summary(%{event: "ping"}), do: "Test event"

  defp delivered_summary(%{payload: %{"response" => %{"state" => state} = response}}) do
    by = if is_binary(response["author"]), do: " by #{response["author"]}", else: ""

    case state do
      "approved" -> "Approved" <> by
      "changes_requested" -> "Changes requested" <> by
      "commented" -> "Commented" <> by
      _ -> "Delivered"
    end
  end

  defp delivered_summary(_delivery), do: "Delivered"

  defp field_errors(form, field) do
    Enum.map(form[field].errors, &translate_error/1)
  end

  defp review_title(review) do
    review.title || review.first_file_path || review.token
  end
end
