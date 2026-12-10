defmodule CritWeb.ApiController do
  use CritWeb, :controller

  alias Crit.Accounts.Scope
  alias Crit.Reviews
  alias Crit.Output
  alias Crit.Settings

  # Scopes a service-account token needs per action. Users and anonymous
  # callers are not affected. Actions left out are refused to service
  # accounts (the test-only seed actions, `share_policy`, which runs outside
  # ApiAuth, and `options`, which LocalhostCors answers first).
  plug CritWeb.Plugs.RequireTokenScope,
    create: ["reviews:write"],
    update: ["reviews:write"],
    delete_review: ["reviews:delete"],
    document: ["reviews:read"],
    comments_list: ["comments:read"],
    export_review: ["reviews:read", "comments:read"],
    export_comments: ["comments:read"],
    responses_list: ["comments:read"],
    create_response: ["comments:write"],
    status: ["reviews:read"]

  # 30 write requests per minute per IP, or per service account
  plug :rate_limit_write when action in [:create, :update, :create_response]

  # Agents poll /status: 60 per minute per review, per IP or service account
  plug :rate_limit_status when action == :status

  def create(conn, %{"files" => files} = params) when is_list(files) and files != [] do
    review_round = params["review_round"]
    cli_args = params["cli_args"]
    comments = params["comments"] || []
    review_comments = params["review_comments"] || []
    org_slug = params["org"]
    visibility = parse_visibility(params["visibility"])
    comment_policy = params["comment_policy"]
    review_type = parse_review_type(params["review_type"])
    scope = api_scope(conn)
    max_comments = Settings.get().max_comments_per_review

    cond do
      length(comments) + length(review_comments) > max_comments ->
        conn |> put_status(422) |> json(%{error: "Too many comments (max #{max_comments})"})

      length(files) > 200 ->
        conn |> put_status(422) |> json(%{error: "Too many files (max 200)"})

      true ->
        case Reviews.create_review(scope, files, review_round, comments, review_comments,
               cli_args: cli_args,
               repo_name: params["repo_name"],
               org: org_slug,
               visibility: visibility,
               comment_policy: comment_policy,
               review_type: review_type,
               responses: params["responses"]
             ) do
          {:ok, review} ->
            url = CritWeb.Endpoint.url() <> ~p"/r/#{review.token}"

            conn
            |> put_status(201)
            |> json(%{
              url: url,
              delete_token: review.delete_token,
              comment_policy: review.comment_policy
            })

          {:error, :total_size_exceeded} ->
            conn |> put_status(422) |> json(%{error: "Total file size exceeds 10 MB limit"})

          {:error, :org_not_found} ->
            conn |> put_status(404) |> json(%{error: "Organization not found"})

          {:error, :not_a_member} ->
            conn |> put_status(403) |> json(%{error: "You are not a member of this organization"})

          {:error, reason}
          when reason in [
                 :comment_policy_not_allowed,
                 :visibility_not_allowed,
                 :invalid_comment_policy,
                 :invalid_visibility
               ] ->
            policy_error(conn, reason)

          {:error, %Ecto.Changeset{} = changeset} ->
            errors = Ecto.Changeset.traverse_errors(changeset, fn {msg, _opts} -> msg end)
            conn |> put_status(422) |> json(%{error: "Validation failed", details: errors})
        end
    end
  end

  def create(conn, %{"content" => content} = params) do
    filename = params["filename"]
    review_round = params["review_round"]
    cli_args = params["cli_args"]
    comments = params["comments"] || []
    review_comments = params["review_comments"] || []
    org_slug = params["org"]
    visibility = parse_visibility(params["visibility"])
    comment_policy = params["comment_policy"]
    review_type = parse_review_type(params["review_type"])
    scope = api_scope(conn)

    file_path = filename || "document"
    files = [%{"path" => file_path, "content" => content}]
    comments_with_file = Enum.map(comments, &Map.put_new(&1, "file", file_path))
    max_comments = Settings.get().max_comments_per_review

    cond do
      length(comments) + length(review_comments) > max_comments ->
        conn
        |> put_status(422)
        |> json(%{error: "Too many comments (max #{max_comments})"})

      true ->
        case Reviews.create_review(
               scope,
               files,
               review_round,
               comments_with_file,
               review_comments,
               cli_args: cli_args,
               repo_name: params["repo_name"],
               org: org_slug,
               visibility: visibility,
               comment_policy: comment_policy,
               review_type: review_type,
               responses: params["responses"]
             ) do
          {:ok, review} ->
            url = CritWeb.Endpoint.url() <> ~p"/r/#{review.token}"

            conn
            |> put_status(201)
            |> json(%{
              url: url,
              delete_token: review.delete_token,
              comment_policy: review.comment_policy
            })

          {:error, :total_size_exceeded} ->
            conn |> put_status(422) |> json(%{error: "Total file size exceeds 10 MB limit"})

          {:error, :org_not_found} ->
            conn |> put_status(404) |> json(%{error: "Organization not found"})

          {:error, :not_a_member} ->
            conn |> put_status(403) |> json(%{error: "You are not a member of this organization"})

          {:error, reason}
          when reason in [
                 :comment_policy_not_allowed,
                 :visibility_not_allowed,
                 :invalid_comment_policy,
                 :invalid_visibility
               ] ->
            policy_error(conn, reason)

          {:error, %Ecto.Changeset{} = changeset} ->
            errors = Ecto.Changeset.traverse_errors(changeset, fn {msg, _opts} -> msg end)
            conn |> put_status(422) |> json(%{error: "Validation failed", details: errors})
        end
    end
  end

  def create(conn, _params) do
    conn |> put_status(422) |> json(%{error: "content is required"})
  end

  def share_policy(conn, _params) do
    policy = Settings.share_policy()

    json(conn, %{
      allowed_comment_policies: policy.allowed_comment_policies,
      allowed_review_visibilities: policy.allowed_review_visibilities
    })
  end

  def document(conn, %{"token" => token}) do
    with %{} = review <- Reviews.get_by_token(token),
         :ok <- Reviews.check_org_access(review, api_scope(conn)) do
      files =
        Enum.map(review.files, fn f ->
          %{path: f.file_path, content: f.content, status: f.status}
        end)

      json(conn, %{
        files: files,
        visibility: review.visibility,
        comment_policy: review.comment_policy
      })
    else
      _ -> not_found(conn)
    end
  end

  # Published comments only. `?include_drafts=1` adds the caller's own
  # drafts (`pending: true`): released CLIs don't know drafts and would
  # re-share them as published comments.
  def comments_list(conn, %{"token" => token} = params) do
    scope = api_scope(conn)
    reader = if params["include_drafts"] in ["1", "true"], do: scope, else: nil

    with %{} = review <- get_review_for(token, reader),
         :ok <- Reviews.check_org_access(review, scope) do
      json(conn, Enum.map(visible_comments(review), &Reviews.serialize_comment/1))
    else
      _ -> not_found(conn)
    end
  end

  def export_review(conn, %{"token" => token}) do
    scope = api_scope(conn)

    with %{} = review <- Reviews.get_by_token(token, scope),
         :ok <- Reviews.check_org_access(review, scope) do
      comments = visible_comments(review)
      files = Enum.map(review.files, fn f -> %{path: f.file_path, content: f.content} end)

      md =
        "<!-- crit-comment-policy: #{review.comment_policy} -->\n" <>
          "<!-- crit-visibility: #{review.visibility} -->\n" <>
          Output.generate_multi_file_review_md(files, comments)

      conn
      |> put_resp_content_type("text/markdown")
      |> put_resp_header("content-disposition", ~s(attachment; filename="review.md"))
      |> send_resp(200, md)
    else
      _ -> not_found(conn)
    end
  end

  def export_comments(conn, %{"token" => token}) do
    scope = api_scope(conn)

    with %{} = review <- Reviews.get_by_token(token, scope),
         :ok <- Reviews.check_org_access(review, scope) do
      comments = visible_comments(review)
      files = Enum.map(review.files, fn f -> %{path: f.file_path} end)
      base_url = CritWeb.Endpoint.url()
      json(conn, Output.multi_file_comments_json(review, files, comments, base_url))
    else
      _ -> not_found(conn)
    end
  end

  # The demo review is open to anyone — anon visitors can comment on it. The
  # API export must show only the seeded demo comments (and their seeded
  # replies), not visitor comments. The demo content is seeded with a known
  # set of comment IDs (config-driven so tests/dev can set their own); anything
  # outside that set is a visitor comment and gets hidden in the export.
  defp get_review_for(token, nil), do: Reviews.get_by_token(token)
  defp get_review_for(token, scope), do: Reviews.get_by_token(token, scope)

  defp visible_comments(review) do
    demo_token = Application.get_env(:crit, :demo_review_token)

    if review.token == demo_token do
      demo_ids = MapSet.new(Application.get_env(:crit, :demo_comment_ids, []))

      review.comments
      |> Enum.filter(&MapSet.member?(demo_ids, &1.id))
      |> Enum.map(fn c ->
        filtered_replies =
          case c.replies do
            %Ecto.Association.NotLoaded{} -> %Ecto.Association.NotLoaded{}
            replies -> Enum.filter(replies, &MapSet.member?(demo_ids, &1.id))
          end

        %{c | replies: filtered_replies}
      end)
    else
      review.comments
    end
  end

  @doc """
  `GET /api/reviews/:token/responses`: every response on the review, oldest
  first, as a bare JSON array (see `Crit.Reviews.serialize_responses_for_api/2`).
  Same access as `GET /comments`.
  """
  def responses_list(conn, %{"token" => token}) do
    with %{} = review <- Reviews.get_by_token(token),
         :ok <- Reviews.check_org_access(review, api_scope(conn)) do
      json(conn, Reviews.serialize_responses_for_api(review, Reviews.list_responses(review)))
    else
      _ -> not_found(conn)
    end
  end

  @doc """
  `POST /api/reviews/:token/responses` with `{state, body}`: submits a
  response from the bearer (a user or a service account) and publishes the
  caller's drafts on the review. 201 with the response.
  """
  def create_response(conn, %{"token" => token} = params) do
    scope = api_scope(conn)

    with %{} = review <- Reviews.get_by_token(token),
         :ok <- Reviews.check_org_access(review, scope) do
      case Reviews.submit_response(scope, review, Map.take(params, ["state", "body"])) do
        {:ok, response} ->
          [json] = Reviews.serialize_responses_for_api(review, [response])
          conn |> put_status(201) |> json(json)

        {:error, :cannot_respond} ->
          conn
          |> put_status(401)
          |> json(%{error: "Sign in (crit auth login) to submit a response"})

        {:error, :state_not_allowed} ->
          conn
          |> put_status(403)
          |> json(%{error: "The review's creator can only submit a commented response"})

        {:error, :invalid_state} ->
          conn
          |> put_status(422)
          |> json(%{error: "state must be commented, approved or changes_requested"})

        {:error, :nothing_to_send} ->
          conn
          |> put_status(422)
          |> json(%{
            error: "nothing_to_send",
            message: "commented and changes_requested need a body or a draft comment"
          })

        {:error, reason} when reason in [:comments_disallowed, :comments_require_login] ->
          conn
          |> put_status(403)
          |> json(%{error: "Comments are turned off on this review; delete your drafts first"})

        {:error, %Ecto.Changeset{} = changeset} ->
          errors = Ecto.Changeset.traverse_errors(changeset, fn {msg, _opts} -> msg end)
          conn |> put_status(422) |> json(%{error: "Validation failed", details: errors})
      end
    else
      _ -> not_found(conn)
    end
  end

  @doc """
  `GET /api/reviews/:token/status`: what an agent polls to learn whether
  someone responded (see `Crit.Reviews.review_status/1` for the shape). Sends
  an ETag and answers a matching `If-None-Match` with 304. Never cached.
  """
  def status(conn, %{"token" => token}) do
    with %{} = review <- Reviews.get_by_token(token),
         :ok <- Reviews.check_org_access(review, api_scope(conn)) do
      body = review |> Reviews.review_status() |> Jason.encode!()
      etag = ~s("#{:crypto.hash(:sha256, body) |> Base.url_encode64(padding: false)}")

      conn =
        conn
        |> put_resp_header("cache-control", "no-store")
        |> put_resp_header("etag", etag)

      if etag_matches?(get_req_header(conn, "if-none-match"), etag) do
        send_resp(conn, 304, "")
      else
        conn |> put_resp_content_type("application/json") |> send_resp(200, body)
      end
    else
      _ -> not_found(conn)
    end
  end

  defp etag_matches?(headers, etag) do
    headers
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.map(&(&1 |> String.trim() |> String.trim_leading("W/")))
    |> Enum.any?(&(&1 == etag or &1 == "*"))
  end

  def update(conn, %{"token" => token} = params) do
    # `comments` is taken only when present. A missing key is not "delete
    # every comment". `review_round` is accepted and ignored; the server
    # owns the round counter.
    delete_token = params["delete_token"]

    payload =
      Map.take(params, ["files", "comments", "responses", "review_round", "cli_args", "repo_name"])

    scope = api_scope(conn)

    with {:ok, existing_review} <- get_upsert_review(token, delete_token),
         :ok <- upsert_access(existing_review, scope),
         :ok <- validate_upsert_comment_policy(scope, existing_review, params) do
      case Reviews.upsert_review(scope, token, delete_token, payload) do
        {:ok, :updated, review} ->
          respond_with_upsert(conn, scope, review, params, true)

        {:ok, :no_changes, review} ->
          respond_with_upsert(conn, scope, review, params, false)

        {:error, :not_found} ->
          not_found(conn)

        {:error, :unauthorized} ->
          conn |> put_status(401) |> json(%{error: "unauthorized"})

        {:error, :forbidden} ->
          forbidden_token_actor(conn)

        {:error, %Ecto.Changeset{} = changeset} ->
          errors = Ecto.Changeset.traverse_errors(changeset, fn {msg, _opts} -> msg end)
          conn |> put_status(422) |> json(%{error: "Validation failed", details: errors})

        {:error, :round_conflict} ->
          conn
          |> put_status(409)
          |> json(%{error: "The review was shared again at the same time. Share again."})
      end
    else
      {:error, :not_found} ->
        not_found(conn)

      {:error, :unauthorized} ->
        conn |> put_status(401) |> json(%{error: "unauthorized"})

      {:error, :no_org_access} ->
        not_found(conn)

      {:error, :forbidden} ->
        forbidden_token_actor(conn)

      {:error, :comment_policy_not_allowed} ->
        policy_error(conn, :comment_policy_not_allowed)

      {:error, :invalid_comment_policy} ->
        policy_error(conn, :invalid_comment_policy)
    end
  end

  # The delete_token alone is not enough: the caller must still be allowed to
  # see the review (org membership, or the service account's own org) and,
  # for service-account reviews, be that service account.
  defp upsert_access(review, scope) do
    with {:org, :ok} <- {:org, Reviews.check_org_access(review, scope)},
         :ok <- Reviews.check_token_actor(scope, review) do
      :ok
    else
      {:org, _} -> {:error, :no_org_access}
      {:error, :forbidden} -> {:error, :forbidden}
    end
  end

  defp forbidden_token_actor(conn) do
    conn
    |> put_status(403)
    |> json(%{
      error:
        "This review can only be changed by the service account that created it, with its token"
    })
  end

  defp get_upsert_review(token, delete_token) do
    case Reviews.get_by_token(token) do
      nil -> {:error, :not_found}
      %{delete_token: ^delete_token} = review -> {:ok, review}
      _review -> {:error, :unauthorized}
    end
  end

  defp validate_upsert_comment_policy(scope, review, %{"comment_policy" => raw})
       when is_binary(raw) do
    if !can_manage_comment_policy?(scope, review) do
      :ok
    else
      validate_owner_comment_policy(review, raw)
    end
  end

  defp validate_upsert_comment_policy(_scope, _review, _params), do: :ok

  defp validate_owner_comment_policy(review, raw) do
    with {:ok, policy} <- parse_comment_policy(raw) do
      cond do
        policy == review.comment_policy -> :ok
        Settings.comment_policy_allowed?(policy) -> :ok
        true -> {:error, :comment_policy_not_allowed}
      end
    else
      :error -> {:error, :invalid_comment_policy}
    end
  end

  defp can_manage_comment_policy?(%Scope{} = scope, %{service_account_id: owner_sa_id})
       when not is_nil(owner_sa_id),
       do: Scope.service_account_id(scope) == owner_sa_id

  defp can_manage_comment_policy?(%Scope{} = scope, %{user_id: owner_id})
       when not is_nil(owner_id),
       do: Scope.user_id(scope) == owner_id

  defp can_manage_comment_policy?(_scope, _review), do: false

  defp respond_with_upsert(conn, scope, review, params, changed) do
    case maybe_update_comment_policy(scope, review, params) do
      {:ok, review} ->
        url = CritWeb.Endpoint.url() <> ~p"/r/#{review.token}"

        json(conn, %{
          url: url,
          review_round: review.review_round,
          changed: changed,
          comment_policy: review.comment_policy
        })

      {:error, :comment_policy_not_allowed} ->
        policy_error(conn, :comment_policy_not_allowed)

      {:error, :invalid_comment_policy} ->
        policy_error(conn, :invalid_comment_policy)
    end
  end

  defp maybe_update_comment_policy(scope, review, %{"comment_policy" => raw})
       when is_binary(raw) do
    if !can_manage_comment_policy?(scope, review) do
      {:ok, review}
    else
      update_owner_comment_policy(scope, review, raw)
    end
  end

  defp maybe_update_comment_policy(_scope, review, _params), do: {:ok, review}

  defp update_owner_comment_policy(scope, review, raw) do
    with {:ok, policy} <- parse_comment_policy(raw),
         {:ok, updated} <- Reviews.update_review(scope, review.id, %{comment_policy: policy}) do
      {:ok, updated}
    else
      {:error, :comment_policy_not_allowed} -> {:error, :comment_policy_not_allowed}
      :error -> {:error, :invalid_comment_policy}
      _ -> {:ok, review}
    end
  end

  defp parse_comment_policy("open"), do: {:ok, :open}
  defp parse_comment_policy("logged_in_only"), do: {:ok, :logged_in_only}
  defp parse_comment_policy("disallowed"), do: {:ok, :disallowed}
  defp parse_comment_policy(_), do: :error

  defp policy_error(conn, :comment_policy_not_allowed),
    do: conn |> put_status(422) |> json(%{error: "Comment mode is not allowed on this instance"})

  defp policy_error(conn, :visibility_not_allowed),
    do:
      conn
      |> put_status(422)
      |> json(%{error: "Review visibility is not allowed on this instance"})

  defp policy_error(conn, :invalid_comment_policy),
    do: conn |> put_status(422) |> json(%{error: "Invalid comment policy"})

  defp policy_error(conn, :invalid_visibility),
    do: conn |> put_status(422) |> json(%{error: "Invalid visibility"})

  def delete_review(conn, %{"delete_token" => delete_token})
      when is_binary(delete_token) and delete_token != "" do
    case Reviews.delete_by_delete_token(api_scope(conn), delete_token) do
      :ok ->
        send_resp(conn, 204, "")

      {:error, :not_found} ->
        not_found(conn)

      {:error, :forbidden} ->
        forbidden_token_actor(conn)

      {:error, :delete_failed} ->
        conn |> put_status(500) |> json(%{error: "Failed to delete review"})
    end
  end

  def delete_review(conn, _params) do
    conn |> put_status(400) |> json(%{error: "delete_token is required"})
  end

  if Mix.env() in [:test, :dev] do
    def seed_comment(conn, %{"token" => token} = params) do
      case Reviews.get_by_token(token) do
        nil ->
          not_found(conn)

        review ->
          comment_scope = params["scope"] || if(params["file"], do: "line", else: "review")

          attrs =
            if comment_scope == "review" do
              %{
                "body" => params["body"] || "web reviewer comment",
                "scope" => "review"
              }
            else
              %{
                "start_line" => params["start_line"] || 1,
                "end_line" => params["end_line"] || 1,
                "body" => params["body"] || "web reviewer comment",
                "file_path" => params["file"] || hd(review.files).file_path,
                "scope" => comment_scope
              }
            end

          scope = Scope.for_visitor("integration-test", params["author"] || "WebReviewer")
          {:ok, comment} = Reviews.create_comment(scope, review, attrs)

          json(conn, Reviews.serialize_comment(comment))
      end
    end

    def seed_user(conn, params) do
      name = params["name"] || "Test User"
      # Random, not System.unique_integer: that restarts with the server, and
      # the e2e database outlives it, so a repeated email would return an
      # older user.
      suffix = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
      email = params["email"] || "test-#{suffix}@example.com"
      provider_uid = "test-#{suffix}"

      {:ok, user} =
        Crit.Accounts.find_or_create_from_oauth("test", %{
          "sub" => provider_uid,
          "name" => name,
          "email" => email,
          "picture" => nil
        })

      {:ok, {plaintext, _record}} = Crit.Accounts.create_token(user, "integration-test")

      json(conn, %{user_id: user.id, name: user.name, email: user.email, token: plaintext})
    end

    def seed_org(conn, params) do
      user_id = params["user_id"] || raise "user_id required"
      name = params["name"] || "Test Org"

      slug =
        params["slug"] ||
          "test-org-#{:crypto.strong_rand_bytes(6) |> Base.encode16(case: :lower)}"

      user = Crit.Repo.get!(Crit.User, user_id)
      scope = Crit.Accounts.Scope.for_user(user)

      {:ok, org} = Crit.Organizations.create_organization(scope, %{name: name, slug: slug})

      json(conn, %{id: org.id, name: org.name, slug: org.slug})
    end

    def seed_resolve(conn, %{"token" => token, "comment_id" => comment_id} = params) do
      case Reviews.get_by_token(token) do
        nil ->
          not_found(conn)

        review ->
          # Authorize as the review owner if there is one; otherwise use a
          # visitor scope matching the seed-comment author so resolution is
          # permitted under the comment-author rule.
          scope =
            if review.user_id do
              Scope.for_user(Crit.Repo.get!(Crit.User, review.user_id))
            else
              Scope.for_visitor("integration-test", params["author"] || "WebReviewer")
            end

          resolved = Map.get(params, "resolved", true)

          {:ok, comment} = Reviews.resolve_comment(scope, comment_id, resolved, review.id)
          json(conn, Reviews.serialize_comment(comment))
      end
    end

    def seed_reply(conn, %{"token" => token, "comment_id" => comment_id} = params) do
      case Reviews.get_by_token(token) do
        nil ->
          not_found(conn)

        review ->
          scope = Scope.for_visitor("integration-test", params["author"] || "WebReviewer")

          {:ok, reply} =
            Reviews.create_reply(
              scope,
              comment_id,
              %{"body" => params["body"] || "web reviewer reply"},
              review.id
            )

          json(conn, Reviews.serialize_reply(reply))
      end
    end

    # Browser-session login for security/isolation E2E: writes the app session
    # cookie for a previously seeded user so Playwright can drive a victim
    # browser context authenticated against the canonical host. NEVER compiled
    # into :prod (router only mounts this under `Mix.env() in [:test, :dev]`).
    # The route is GET-only (no CSRF concern in test/dev, and Playwright can't
    # easily POST-with-csrf-test-helper-token through page.goto).
    def login_as(conn, %{"user_id" => user_id}) do
      user = Crit.Repo.get!(Crit.User, user_id)
      conn = CritWeb.UserAuth.log_in_user(conn, user)
      json(conn, %{ok: true, user_id: user.id, email: user.email})
    end
  end

  # Handled by LocalhostCors plug — this action is never reached.
  def options(conn, _params), do: send_resp(conn, 204, "")

  # The scope ApiAuth resolved from the bearer token (user or service
  # account). The API pipeline does not run the browser pipeline, so there
  # is no session scope here; no token means an empty, anonymous scope.
  defp api_scope(conn), do: conn.assigns[:current_scope] || %Scope{}

  # Rate-limit POST /api/reviews and PUT /api/reviews/:token: 30 per minute
  # per IP, or per service account (agents often share CI egress IPs).
  # Disabled in E2E test mode to avoid test flakiness.
  defp rate_limit_write(conn, _opts) do
    if System.get_env("E2E") == "true" do
      conn
    else
      key =
        case Scope.service_account_id(api_scope(conn)) do
          nil -> "write:" <> (conn.remote_ip |> :inet.ntoa() |> to_string())
          sa_id -> "write:sa:" <> sa_id
        end

      case Crit.RateLimit.hit(key, :timer.minutes(1), 30) do
        {:allow, _} ->
          conn

        {:deny, retry_after} ->
          conn
          |> put_resp_header("retry-after", Integer.to_string(div(retry_after, 1000)))
          |> put_status(429)
          |> json(%{error: "Too many requests"})
          |> halt()
      end
    end
  end

  defp rate_limit_status(conn, _opts) do
    if e2e_throttles_disabled?() do
      conn
    else
      caller =
        case Scope.service_account_id(api_scope(conn)) do
          nil -> conn.remote_ip |> :inet.ntoa() |> to_string()
          sa_id -> "sa:" <> sa_id
        end

      key = "status:#{conn.path_params["token"]}:#{caller}"

      case Crit.RateLimit.hit(key, :timer.minutes(1), 60) do
        {:allow, _} ->
          conn

        {:deny, retry_after} ->
          conn
          |> put_resp_header("retry-after", Integer.to_string(div(retry_after, 1000)))
          |> put_status(429)
          |> json(%{error: "Too many requests"})
          |> halt()
      end
    end
  end

  # Set only by config/test.exs, and only when the Playwright server boots
  # it (E2E=true): ExUnit keeps these throttles on and tests them.
  defp e2e_throttles_disabled? do
    Application.get_env(:crit, __MODULE__, [])[:e2e_throttles_disabled] == true
  end

  defp parse_visibility("unlisted"), do: :unlisted
  defp parse_visibility("public"), do: :public
  defp parse_visibility("organization"), do: :organization
  defp parse_visibility(nil), do: nil
  defp parse_visibility(value), do: value

  defp parse_review_type("preview"), do: "preview"
  defp parse_review_type(_), do: "files"

  # Track invalid token lookups: 10 per 5 minutes per IP, then return 429.
  # Off in E2E test mode, like the write limit: access-matrix specs expect
  # many 404s from one IP.
  defp not_found(conn) do
    ip = conn.remote_ip |> :inet.ntoa() |> to_string()

    if System.get_env("E2E") == "true" do
      conn |> put_status(404) |> json(%{error: "Not found"})
    else
      case Crit.RateLimit.hit("invalid_token:#{ip}", :timer.minutes(5), 10) do
        {:allow, _} -> conn |> put_status(404) |> json(%{error: "Not found"})
        {:deny, _} -> conn |> put_status(429) |> json(%{error: "Too many requests"})
      end
    end
  end
end
