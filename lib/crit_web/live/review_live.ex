defmodule CritWeb.ReviewLive do
  use CritWeb, :live_view

  alias Crit.Accounts.Scope
  alias Crit.Review
  alias Crit.Reviews
  alias Crit.Settings

  # Auth is gated by the router's :require_review_scope on_mount hook
  # (CritWeb.UserAuth), which also assigns :current_scope. On selfhosted+OAuth,
  # unauthenticated visitors are redirected before mount/3 runs.

  @pubsub Crit.PubSub

  # Same text as crit's 409 toast for a line comment on a changed file.
  @stale_round_message "This file changed after you selected these lines. Reload the file if needed, then select the lines again. Your text is kept."

  @impl true
  def mount(%{"token" => token}, session, socket) do
    scope = socket.assigns.current_scope
    auth_required = Crit.Config.selfhosted_oauth?()
    # Read by the root layout: the reader's light/dark theme and the display
    # settings rendered markdown follows, applied as CSS before first paint
    # (see CritWeb.ThemePalette, CritWeb.ReviewDisplay).
    socket =
      socket
      |> assign(:crit_palette, CritWeb.ThemePalette.for_cookie(session["crit_settings"]))
      |> assign(:crit_display, CritWeb.ReviewDisplay.for_cookie(session["crit_settings"]))

    mount_review(token, socket, scope, auth_required)
  end

  defp mount_review(token, socket, %Scope{} = scope, auth_required) do
    # Loads the comments this reader may see: published ones plus their own
    # drafts (Reviews.visible_comments/2).
    case Reviews.get_by_token(token, scope) do
      nil ->
        raise CritWeb.NotFoundError

      review ->
        case Reviews.check_org_access(review, scope) do
          :ok -> :ok
          {:error, :unauthorized} -> raise CritWeb.NotFoundError
        end

        demo? = review.token == Application.get_env(:crit, :demo_review_token)
        identity = scope.identity
        display_name = scope.display_name
        user_id = Scope.user_id(scope)

        public? = review.visibility == :public
        owner? = user_id != nil and user_id == review.user_id

        canonical_url =
          if public?, do: CritWeb.Endpoint.url() <> "/r/#{review.token}", else: nil

        preview? = review.review_type == :preview

        files_data =
          Enum.map(review.files, fn f ->
            %{
              path: f.file_path,
              content: f.content,
              position: f.position,
              status: f.status,
              generated: f.generated,
              encoding: f.encoding,
              lang: f.lang,
              file_type: f.file_type
            }
          end)

        socket =
          if connected?(socket) do
            Phoenix.PubSub.subscribe(@pubsub, "review:#{token}")
            Reviews.touch_last_activity(review)

            comments =
              review.comments
              |> filter_demo_comments(demo?, identity, user_id)

            push_event(socket, "init", %{
              comments: serialize_comments(comments),
              display_name: display_name,
              files: files_data,
              can_comment: can_comment?(scope, review),
              can_respond: Reviews.can_respond?(scope),
              responses:
                review |> Reviews.list_responses() |> Enum.map(&Reviews.serialize_response/1),
              is_admin: Crit.Authorization.admin?(scope),
              review_type: to_string(review.review_type),
              review_round: review.review_round
            })
          else
            socket
          end

        file_paths = review.files |> Enum.map(& &1.file_path) |> Enum.join(" ")

        auth_note =
          if auth_required do
            " The server requires authentication — include the header `Authorization: Bearer <token>` in all fetch requests, where <token> is your API token from the dashboard. You can also set CRIT_AUTH_TOKEN in your environment or add `\"auth_token\": \"<token>\"` to ~/.crit.config.json — `crit share` reads this automatically."
          else
            ""
          end

        cli_args = review.cli_args || []

        local_prompt_text =
          "Run `crit fetch` to pull the latest review comments (it prints the review file path and each comment). " <>
            "If you need the full comment text, read the review file — run `crit status` to find its path. " <>
            "Address each unresolved comment in the relevant file at the referenced location, " <>
            "then reply with `crit comment --reply-to <id> --author 'Claude Code' '<what you did>'`. " <>
            "When all comments are addressed, run `crit share #{file_paths}` to post the updated files and replies back." <>
            if(cli_args != [],
              do:
                " Then run `crit #{Enum.join(cli_args, " ")}` to refresh the local review session with your changes.",
              else: ""
            )

        export_url = CritWeb.Endpoint.url() <> ~p"/api/export/#{review.token}/review"

        full_export_prompt_text =
          "Please fetch #{export_url} — this contains the full plan with review comments " <>
            "interjected inline.#{auth_note} Implement the plan while addressing each review comment."

        {:ok,
         socket
         |> assign(:review, review)
         |> assign(:oauth_configured, Crit.Config.oauth_configured?())
         |> assign(:auth_required, auth_required)
         |> assign(:demo?, demo?)
         |> assign(:preview?, preview?)
         |> assign(:local_prompt_text, local_prompt_text)
         |> assign(:full_export_prompt_text, full_export_prompt_text)
         |> assign(:prompt_mode, "local")
         |> assign(
           :has_previous_round,
           review.review_round > 1 &&
             Reviews.has_round_snapshots?(review.id, review.review_round - 1)
         )
         |> assign(:show_round_diff, false)
         |> assign(:newer_round?, false)
         |> assign(:prev_round_snapshots, %{})
         |> assign(:diff_mode, "split")
         |> assign(:page_title, review_page_title(review))
         |> assign(
           :meta_description,
           "Shared review of #{Reviews.display_filename(review)} on Crit. View inline comments and add your own feedback."
         )
         |> assign(:noindex, not public?)
         |> assign(:og_type, "article")
         |> assign(:canonical_url, canonical_url)
         |> assign(:owner?, owner?)
         |> assign(:comment_policy, review.comment_policy)
         |> assign(:share_policy, Settings.share_policy())
         |> assign(:can_comment?, can_comment?(scope, review))
         |> assign(:response_states, Reviews.allowed_response_states(scope, review))
         |> assign(:draft_count, Enum.count(review.comments, & &1.pending))
         |> assign(:current_path, ~p"/r/#{review.token}"), layout: {CritWeb.Layouts, :review}}
    end
  end

  # The reader picked another light or dark theme in Settings. The browser has
  # already written the `crit-settings` cookie; reply with the validated pair
  # and its stylesheet so the page re-themes without a reload.
  def handle_event("theme_palette", params, socket) do
    {:reply, CritWeb.ThemePalette.reply(params), socket}
  end

  def handle_event("make_public", _params, socket) do
    scope = socket.assigns.current_scope
    review = socket.assigns.review

    case Reviews.make_public(scope, review.id) do
      {:ok, updated} ->
        canonical_url = CritWeb.Endpoint.url() <> "/r/#{updated.token}"
        merged = Map.merge(review, Map.take(updated, [:visibility]))

        {:noreply,
         socket
         |> assign(:review, merged)
         |> assign(:noindex, false)
         |> assign(:canonical_url, canonical_url)
         |> put_flash(:info, "Review is now public. Search engines may index it.")}

      {:error, :already_public} ->
        {:noreply, put_flash(socket, :info, "Review is already public.")}

      {:error, :visibility_not_allowed} ->
        {:noreply, put_flash(socket, :error, "Public reviews are disabled on this instance.")}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, "Not allowed.")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Could not make the review public.")}
    end
  end

  def handle_event("update_comment_policy", %{"policy" => raw}, socket) do
    scope = socket.assigns.current_scope
    review = socket.assigns.review

    with {:ok, policy} <- parse_comment_policy(raw),
         {:ok, updated} <- Reviews.update_review(scope, review.id, %{comment_policy: policy}) do
      merged = Map.merge(review, Map.take(updated, [:comment_policy]))

      {:noreply,
       socket
       |> assign(:review, merged)
       |> assign(:comment_policy, updated.comment_policy)
       |> assign(:can_comment?, can_comment?(scope, updated))
       |> push_event("policy_changed", %{can_comment: can_comment?(scope, updated)})
       |> put_flash(:info, flash_for_policy(updated.comment_policy))}
    else
      :error ->
        {:noreply, put_flash(socket, :error, "Invalid comment policy.")}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, "Not allowed.")}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "Review not found.")}

      {:error, :comment_policy_not_allowed} ->
        {:noreply, put_flash(socket, :error, "That comment mode is disabled on this instance.")}

      {:error, %Ecto.Changeset{}} ->
        {:noreply, put_flash(socket, :error, "Could not update the comment policy.")}
    end
  end

  def handle_event("delete_review", _params, socket) do
    %{review: review, current_scope: scope} = socket.assigns

    case Reviews.delete_review(scope, review.id) do
      :ok ->
        {:noreply,
         socket
         |> put_flash(:info, "Review deleted.")
         |> redirect(to: ~p"/dashboard")}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, "You can only delete your own reviews.")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Failed to delete review.")}
    end
  end

  def handle_event("set_prompt_mode", %{"mode" => mode}, socket)
      when mode in ["local", "full_export"] do
    {:noreply, assign(socket, :prompt_mode, mode)}
  end

  def handle_event("toggle_round_diff", _params, socket) do
    review = socket.assigns.review

    if socket.assigns.show_round_diff do
      {:noreply,
       socket
       |> assign(show_round_diff: false, prev_round_snapshots: %{})
       |> push_event("round_diff_updated", %{enabled: false, snapshots: %{}})}
    else
      snapshots = Reviews.get_round_snapshots(review.id, review.review_round - 1)

      {:noreply,
       socket
       |> assign(show_round_diff: true, prev_round_snapshots: snapshots)
       |> push_event("round_diff_updated", %{enabled: true, snapshots: snapshots})}
    end
  end

  def handle_event("set_diff_mode", %{"mode" => mode}, socket)
      when mode in ["split", "unified"] do
    {:noreply,
     socket
     |> assign(:diff_mode, mode)
     |> push_event("diff_mode_updated", %{mode: mode})}
  end

  @impl true
  def handle_event(
        "add_comment",
        %{"body" => body} = params,
        socket
      ) do
    %{review: review, current_scope: scope} = socket.assigns
    file_path = params["file_path"]
    comment_scope = params["scope"] || "line"

    attrs =
      %{
        "start_line" => params["start_line"] || 0,
        "end_line" => params["end_line"] || 0,
        "body" => body,
        "scope" => comment_scope
      }
      |> then(fn a ->
        if q = params["quote"], do: Map.put(a, "quote", q), else: a
      end)
      |> then(fn a ->
        if is_integer(params["quote_offset"]),
          do: Map.put(a, "quote_offset", params["quote_offset"]),
          else: a
      end)
      |> then(fn a ->
        if da = params["dom_anchor"], do: Map.put(a, "dom_anchor", da), else: a
      end)

    opts = [file_path: file_path, rendered_round: rendered_round(params["review_round"])]

    case create_comment_for_mode(params["mode"], scope, review, attrs, opts, socket) do
      # A draft goes to its author only. Every other reader learns about it
      # when the response is submitted.
      {:ok, %{pending: true} = comment} ->
        payload = %{comment: Reviews.serialize_comment(comment)}

        {:reply, %{ok: true},
         socket
         |> push_event("comment_added", payload)
         |> update(:draft_count, &(&1 + 1))}

      {:ok, comment} ->
        payload = %{comment: Reviews.serialize_comment(comment)}
        socket = push_event(socket, "comment_added", payload)
        broadcast_from_review(socket, {:comment_added, payload})
        {:reply, %{ok: true}, socket}

      # "Add single comment": the response_submitted broadcast carries the
      # comment to every reader, this one included.
      {:ok, _comment, _response} ->
        {:reply, %{ok: true}, socket}

      # The hook shows the text as a toast and keeps the draft, so no flash.
      {:error, :stale_round} ->
        {:reply, %{ok: false, code: "stale_round", error: @stale_round_message},
         assign(socket, :newer_round?, true)}

      {:error, :rate_limited} ->
        message = response_error_message(:rate_limited)
        {:reply, %{ok: false, error: message}, put_flash(socket, :error, message)}

      {:error, :cannot_respond} ->
        message = "Sign in to start a response."
        {:reply, %{ok: false, error: message}, put_flash(socket, :error, message)}

      {:error, _changeset} ->
        message = "Failed to save comment."
        {:reply, %{ok: false, error: message}, put_flash(socket, :error, message)}
    end
  end

  @impl true
  # From the Finish review control's hook (main half or dialog). The hook
  # checks "something to send" first; submit_response checks it again in its
  # transaction, since this page's draft count can be stale.
  def handle_event("submit_response", params, socket) do
    %{review: review, current_scope: scope} = socket.assigns
    attrs = %{"state" => params["state"], "body" => params["body"]}

    case with(:ok <- throttle_response(socket), do: Reviews.submit_response(scope, review, attrs)) do
      # The response_submitted broadcast updates this page like any other.
      # The hook reads `message` into the page's status region (no toast:
      # it would cover the control).
      {:ok, response} ->
        message = "Review finished: #{response_state_label(response.state)}."
        {:reply, %{ok: true, message: message}, assign(socket, :draft_count, 0)}

      {:error, :nothing_to_send} ->
        {:reply, %{ok: false, code: "nothing_to_send"},
         assign(socket, :draft_count, Reviews.count_drafts(scope, review))}

      # The hook shows the error in the dialog, which covers the flash.
      {:error, reason} ->
        {:reply, %{ok: false, error: response_error_message(reason)}, socket}
    end
  end

  @impl true
  def handle_event("edit_comment", %{"id" => id, "body" => body}, socket) do
    %{current_scope: scope} = socket.assigns

    case Reviews.update_comment(scope, id, body) do
      {:ok, comment} ->
        payload = %{
          id: comment.id,
          body: comment.body,
          updated_at: DateTime.to_iso8601(comment.updated_at)
        }

        socket = push_event(socket, "comment_updated", payload)
        unless comment.pending, do: broadcast_from_review(socket, {:comment_updated, payload})
        {:reply, %{ok: true}, socket}

      {:error, :unauthorized} ->
        message = "You can only edit your own comments."
        {:reply, %{ok: false, error: message}, put_flash(socket, :error, message)}

      {:error, _} ->
        message = "Failed to update comment."
        {:reply, %{ok: false, error: message}, put_flash(socket, :error, message)}
    end
  end

  @impl true
  def handle_event("delete_comment", %{"id" => id}, socket) do
    %{current_scope: scope} = socket.assigns

    case Reviews.delete_comment(scope, id) do
      {:ok, %{pending: true}} ->
        {:reply, %{ok: true},
         socket
         |> push_event("comment_deleted", %{id: id})
         |> update(:draft_count, &max(&1 - 1, 0))}

      {:ok, _} ->
        payload = %{id: id}
        socket = push_event(socket, "comment_deleted", payload)
        broadcast_from_review(socket, {:comment_deleted, payload})
        {:reply, %{ok: true}, socket}

      {:error, :unauthorized} ->
        message = "You can only delete your own comments."
        {:reply, %{ok: false, error: message}, put_flash(socket, :error, message)}

      {:error, _} ->
        message = "Failed to delete comment."
        {:reply, %{ok: false, error: message}, put_flash(socket, :error, message)}
    end
  end

  @impl true
  def handle_event("set_display_name", %{"name" => name}, socket) do
    # Updates the in-memory assign only. The DB update and cross-review
    # broadcast happen in the controller's POST /set-name handler (the JS
    # hook fires both this event and the POST).
    case Crit.DisplayName.normalize(name) do
      nil ->
        {:noreply, socket}

      name ->
        %{current_scope: scope} = socket.assigns
        scope = Scope.put_display_name(scope, name)

        {:noreply,
         socket
         |> assign(:current_scope, scope)
         |> push_event("display_name_updated", %{display_name: name})}
    end
  end

  @impl true
  def handle_event("noop_refresh", _params, socket) do
    broadcast_full_sync(socket.assigns.review)
    {:noreply, socket}
  end

  @impl true
  def handle_event("add_reply", %{"comment_id" => comment_id, "body" => body}, socket) do
    %{review: review, current_scope: scope} = socket.assigns

    case Reviews.create_reply(scope, comment_id, %{"body" => body}, review.id) do
      {:ok, reply} ->
        payload = %{parent_id: comment_id, reply: Reviews.serialize_reply(reply)}
        socket = push_event(socket, "reply_added", payload)
        # A reply in a draft thread stays with the draft's author.
        unless reply.parent.pending, do: broadcast_from_review(socket, {:reply_added, payload})
        {:reply, %{ok: true}, socket}

      {:error, _} ->
        message = "Failed to add reply."
        {:reply, %{ok: false, error: message}, put_flash(socket, :error, message)}
    end
  end

  @impl true
  def handle_event("edit_reply", %{"id" => id, "body" => body}, socket) do
    %{current_scope: scope} = socket.assigns

    case Reviews.update_reply(scope, id, body) do
      {:ok, reply} ->
        payload = %{parent_id: reply.parent_id, id: reply.id, body: reply.body}
        socket = push_event(socket, "reply_updated", payload)
        # Like add_reply: a reply under a draft stays with the draft's author.
        unless reply.parent.pending, do: broadcast_from_review(socket, {:reply_updated, payload})
        {:reply, %{ok: true}, socket}

      {:error, :unauthorized} ->
        message = "You can only edit your own replies."
        {:reply, %{ok: false, error: message}, put_flash(socket, :error, message)}

      {:error, _} ->
        message = "Failed to update reply."
        {:reply, %{ok: false, error: message}, put_flash(socket, :error, message)}
    end
  end

  @impl true
  def handle_event("delete_reply", %{"id" => id}, socket) do
    %{current_scope: scope} = socket.assigns

    case Reviews.delete_reply(scope, id) do
      {:ok, deleted} ->
        payload = %{parent_id: deleted.parent_id, id: id}
        socket = push_event(socket, "reply_deleted", payload)

        unless deleted.parent.pending,
          do: broadcast_from_review(socket, {:reply_deleted, payload})

        {:reply, %{ok: true}, socket}

      {:error, :unauthorized} ->
        message = "You can only delete your own replies."
        {:reply, %{ok: false, error: message}, put_flash(socket, :error, message)}

      {:error, _} ->
        message = "Failed to delete reply."
        {:reply, %{ok: false, error: message}, put_flash(socket, :error, message)}
    end
  end

  @impl true
  def handle_event("resolve_comment", %{"id" => id, "resolved" => resolved}, socket) do
    %{review: review, current_scope: scope} = socket.assigns

    case Reviews.resolve_comment(scope, id, resolved, review.id) do
      {:ok, comment} ->
        payload = %{id: comment.id, resolved: comment.resolved}
        socket = push_event(socket, "comment_resolved", payload)
        unless comment.pending, do: broadcast_from_review(socket, {:comment_resolved, payload})
        {:reply, %{ok: true}, socket}

      {:error, :unauthorized} ->
        message = "Only the comment author or review owner can resolve this."
        {:reply, %{ok: false, error: message}, put_flash(socket, :error, message)}

      {:error, _} ->
        message = "Failed to update comment."
        {:reply, %{ok: false, error: message}, put_flash(socket, :error, message)}
    end
  end

  # Delta broadcast handle_info clauses — forward each event to the client via push_event.
  # comment_added and reply_added apply demo mode filtering; other events pass through
  # because filtered entities never entered client state (harmless no-ops on the JS side).

  @impl true
  def handle_info({:comment_added, %{comment: comment} = payload}, socket) do
    %{demo?: demo?, current_scope: scope} = socket.assigns

    cond do
      # Drafts are never broadcast; this guards against a sender that does.
      Map.get(comment, :pending, false) ->
        {:noreply, socket}

      demo? and comment.author_identity not in ["imported", scope.identity] ->
        {:noreply, socket}

      true ->
        {:noreply, push_event(socket, "comment_added", payload)}
    end
  end

  @impl true
  def handle_info({:response_submitted, payload}, socket) do
    {:noreply, push_event(socket, "response_submitted", payload)}
  end

  @impl true
  def handle_info(:comments_changed, socket) do
    %{demo?: demo?, current_scope: scope, review: review} = socket.assigns

    comments =
      review
      |> Reviews.list_comments(scope)
      |> filter_demo_comments(demo?, scope.identity, Scope.user_id(scope))
      |> serialize_comments()

    {:noreply, push_event(socket, "comments_full_sync", %{comments: comments})}
  end

  @impl true
  def handle_info({:comment_updated, payload}, socket) do
    {:noreply, push_event(socket, "comment_updated", payload)}
  end

  @impl true
  def handle_info({:comment_deleted, payload}, socket) do
    {:noreply, push_event(socket, "comment_deleted", payload)}
  end

  @impl true
  def handle_info({:comment_resolved, payload}, socket) do
    {:noreply, push_event(socket, "comment_resolved", payload)}
  end

  @impl true
  def handle_info({:reply_added, %{reply: reply} = payload}, socket) do
    %{demo?: demo?, current_scope: scope} = socket.assigns

    if demo? and reply.author_identity not in ["imported", scope.identity] do
      {:noreply, socket}
    else
      {:noreply, push_event(socket, "reply_added", payload)}
    end
  end

  @impl true
  def handle_info({:reply_updated, payload}, socket) do
    {:noreply, push_event(socket, "reply_updated", payload)}
  end

  @impl true
  def handle_info({:reply_deleted, payload}, socket) do
    {:noreply, push_event(socket, "reply_deleted", payload)}
  end

  @impl true
  def handle_info({:display_name_changed, payload}, socket) do
    {:noreply, push_event(socket, "display_name_changed", payload)}
  end

  @impl true
  # Cross-tab observer path: no flash and no :owner? recompute — the actor lives
  # in another tab/session, so this socket is just mirroring state, not reacting
  # to its own user's action. Don't mirror the handle_event flash here.
  def handle_info({:policy_changed, review_id, %{comment_policy: new_policy}}, socket) do
    review = socket.assigns.review

    if review.id == review_id do
      scope = socket.assigns.current_scope
      merged = Map.merge(review, %{comment_policy: new_policy})

      {:noreply,
       socket
       |> assign(:review, merged)
       |> assign(:comment_policy, new_policy)
       |> assign(:can_comment?, can_comment?(scope, merged))
       |> push_event("policy_changed", %{can_comment: can_comment?(scope, merged)})}
    else
      {:noreply, socket}
    end
  end

  @impl true
  # The author shared a new round. The page keeps the round it rendered (open
  # forms and drafts stay put) and offers a reload; new line comments on the
  # old round are rejected in add_comment.
  def handle_info({:round_changed, review_id, round}, socket) do
    review = socket.assigns.review

    if review.id == review_id and round > review.review_round do
      {:noreply, assign(socket, :newer_round?, true)}
    else
      {:noreply, socket}
    end
  end

  defp rendered_round(round) when is_integer(round), do: round
  defp rendered_round(_), do: nil

  defp broadcast_from_review(socket, message) do
    token = socket.assigns.review.token
    Phoenix.PubSub.broadcast_from(@pubsub, self(), "review:#{token}", message)
  end

  # Each page reloads the comments its own reader may see: a single list for
  # everyone would carry one reader's drafts to the others.
  defp broadcast_full_sync(%{token: token}) do
    Phoenix.PubSub.broadcast(@pubsub, "review:#{token}", :comments_changed)
  end

  defp serialize_comments(comments) do
    Enum.map(comments, &Reviews.serialize_comment/1)
  end

  # `mode` comes from the comment form: "pending" saves a draft, "single"
  # posts the comment as a one-comment `commented` response. Without it (the
  # form of a reader who can't respond) the comment is posted on its own.
  defp create_comment_for_mode("pending", scope, review, attrs, opts, _socket),
    do: Reviews.create_comment(scope, review, attrs, Keyword.put(opts, :pending, true))

  defp create_comment_for_mode("single", scope, review, attrs, opts, socket) do
    with :ok <- throttle_response(socket),
         do: Reviews.add_single_comment(scope, review, attrs, opts)
  end

  defp create_comment_for_mode(_mode, scope, review, attrs, opts, _socket),
    do: Reviews.create_comment(scope, review, attrs, opts)

  # Each response can send a webhook and notifications, so one reader may
  # submit only so many per review per minute. Keyed on the user (only
  # signed-in readers can respond).
  @responses_per_minute 10
  defp throttle_response(socket) do
    %{review: review, current_scope: scope} = socket.assigns
    key = "response:#{review.id}:#{Scope.user_id(scope)}"

    case Crit.RateLimit.hit(key, :timer.minutes(1), @responses_per_minute) do
      {:allow, _} -> :ok
      {:deny, _} -> {:error, :rate_limited}
    end
  end

  defp response_error_message(:cannot_respond), do: "Sign in to finish a review."

  defp response_error_message(:state_not_allowed),
    do: "You can only comment on your own review."

  defp response_error_message(:invalid_state), do: "Pick Comment, Approve or Request changes."

  defp response_error_message(:comments_disallowed),
    do: "Comments are turned off on this review. Delete your drafts to finish."

  defp response_error_message(:comments_require_login),
    do: "Sign in to comment on this review."

  defp response_error_message(:rate_limited),
    do: "Too many responses in a short time. Wait a minute and try again."

  defp response_error_message(_), do: "Could not submit the response."

  defp filter_demo_comments(comments, false, _identity, _user_id), do: comments

  defp filter_demo_comments(comments, true, identity, user_id) do
    keep? = fn c -> demo_visible?(c, identity, user_id) end

    comments
    |> Enum.filter(keep?)
    |> Enum.map(fn c ->
      filtered_replies =
        case c.replies do
          %Ecto.Association.NotLoaded{} -> %Ecto.Association.NotLoaded{}
          replies -> Enum.filter(replies, keep?)
        end

      %{c | replies: filtered_replies}
    end)
  end

  defp demo_visible?(c, identity, user_id) do
    c.author_identity in ["imported", identity] or
      (not is_nil(user_id) and Map.get(c, :user_id) == user_id)
  end

  @doc false
  def session_opts(conn) do
    %{
      "user_id" => Plug.Conn.get_session(conn, "user_id"),
      "identity" => Plug.Conn.get_session(conn, "identity"),
      "display_name" => Plug.Conn.get_session(conn, "display_name"),
      "request_path" => conn.request_path,
      "crit_settings" => conn.req_cookies[CritWeb.ThemePalette.cookie()]
    }
  end

  defp can_comment?(_scope, %Review{comment_policy: :disallowed}), do: false
  defp can_comment?(%Scope{user: nil}, %Review{comment_policy: :logged_in_only}), do: false
  defp can_comment?(_scope, _review), do: true

  defp parse_comment_policy("open"), do: {:ok, :open}
  defp parse_comment_policy("logged_in_only"), do: {:ok, :logged_in_only}
  defp parse_comment_policy("disallowed"), do: {:ok, :disallowed}
  defp parse_comment_policy(_), do: :error

  defp flash_for_policy(:open), do: "Comments are now open to everyone."
  defp flash_for_policy(:logged_in_only), do: "Only signed-in users can comment now."
  defp flash_for_policy(:disallowed), do: "New comments are turned off for this review."

  @doc false
  def response_state_label(:commented), do: "Comment"
  def response_state_label(:approved), do: "Approve"
  def response_state_label(:changes_requested), do: "Request changes"

  @doc false
  def response_state_hint(:approved), do: "Ready to go"
  def response_state_hint(:changes_requested), do: "Must be fixed first"
  def response_state_hint(:commented), do: "Feedback, no verdict"

  @doc false
  # The review's creator may only comment (allowed_response_states/2).
  def response_creator?(states), do: states == [:commented]

  @doc """
  The verdict the Finish review main button sends and the dialog preselects:
  the creator always Comment, nothing pending Approve, else Comment. Request
  changes is never the default.
  """
  def default_response_state(states, draft_count) do
    cond do
      response_creator?(states) -> :commented
      draft_count == 0 -> :approved
      true -> :commented
    end
  end

  @doc false
  def pending_sr_text(1), do: ", 1 pending comment"
  def pending_sr_text(n), do: ", #{n} pending comments"

  @doc false
  attr :state, :atom, required: true

  def response_icon(%{state: :approved} = assigns) do
    ~H"""
    <svg class="crit-response-icon" viewBox="0 0 16 16" width="16" height="16" aria-hidden="true">
      <circle cx="8" cy="8" r="7" fill="currentColor" />
      <path
        class="crit-response-icon-ink"
        d="M5 8.3l2 2 4-4.4"
        fill="none"
        stroke-width="1.7"
        stroke-linecap="round"
        stroke-linejoin="round"
      />
    </svg>
    """
  end

  def response_icon(%{state: :changes_requested} = assigns) do
    ~H"""
    <svg class="crit-response-icon" viewBox="0 0 16 16" width="16" height="16" aria-hidden="true">
      <circle cx="8" cy="8" r="7" fill="currentColor" />
      <path
        class="crit-response-icon-ink"
        d="M5.6 5.6l4.8 4.8M10.4 5.6l-4.8 4.8"
        fill="none"
        stroke-width="1.7"
        stroke-linecap="round"
      />
    </svg>
    """
  end

  def response_icon(%{state: :commented} = assigns) do
    ~H"""
    <svg class="crit-response-icon" viewBox="0 0 16 16" width="16" height="16" aria-hidden="true">
      <path
        d="M3 2.75h10A1.25 1.25 0 0 1 14.25 4v6.5A1.25 1.25 0 0 1 13 11.75H7.5L4.5 14v-2.25H3A1.25 1.25 0 0 1 1.75 10.5V4A1.25 1.25 0 0 1 3 2.75z"
        fill="none"
        stroke="currentColor"
        stroke-width="1.5"
        stroke-linejoin="round"
      />
    </svg>
    """
  end

  @doc false
  def comment_policy_icon(:open), do: "hero-chat-bubble-left-right"
  def comment_policy_icon(:logged_in_only), do: "hero-user"
  def comment_policy_icon(:disallowed), do: "hero-no-symbol"

  @doc false
  def comment_policy_label(:open), do: "Open"
  def comment_policy_label(:logged_in_only), do: "Login required"
  def comment_policy_label(:disallowed), do: "Disabled"

  @doc false
  def comment_policy_description(:open), do: "Anyone can comment, signed in or not."
  def comment_policy_description(:logged_in_only), do: "Only signed-in users can comment."
  def comment_policy_description(:disallowed), do: "Nobody can post new comments."

  # Mirrors crit's formatReviewTitle: when the share carries a repo name it
  # goes first, so tabs from different repos stay apart when the browser
  # truncates them. Without one the title stays the review's label.
  defp review_page_title(%{repo_name: repo_name} = review)
       when is_binary(repo_name) and repo_name != "" do
    "#{repo_name} · Crit — #{Reviews.display_filename(review)}"
  end

  defp review_page_title(review), do: Reviews.display_filename(review)
end
