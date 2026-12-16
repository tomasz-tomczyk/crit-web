defmodule Crit.Reviews do
  @moduledoc "Context for reviews and comments."

  import Ecto.Query

  alias Crit.{
    DisplayName,
    Repo,
    Review,
    ReviewResponse,
    Comment,
    Notifications,
    ReviewRoundSnapshot,
    ServiceAccount,
    Settings,
    Statistics,
    User,
    Webhooks
  }

  alias Crit.Accounts.Scope
  alias Crit.CommentCarryForward
  alias Crit.Organizations

  @doc "Returns the review-page label used for titles and notification digests."
  def display_filename(review) when is_map(review) do
    case Map.get(review, :title) do
      title when is_binary(title) ->
        if String.trim(title) == "", do: fallback_filename(review), else: title

      _ ->
        fallback_filename(review)
    end
  end

  def display_filename(_review), do: "Review"

  defp fallback_filename(%{files: [%{file_path: path} | _]}) when is_binary(path), do: path

  defp fallback_filename(%{files: [%{"file_path" => path} | _]}) when is_binary(path),
    do: path

  defp fallback_filename(%{first_file_path: path}) when is_binary(path), do: path

  defp fallback_filename(%Review{id: id, review_round: round}) do
    Repo.one(
      from s in ReviewRoundSnapshot,
        where: s.review_id == ^id and s.round_number == ^round,
        order_by: [asc: s.position],
        limit: 1,
        select: s.file_path
    ) || "Review"
  end

  defp fallback_filename(_review), do: "Review"

  @doc """
  Fetch a review by its token, preloading the comments `scope` may see (see
  `visible_comments/2`), sorted by start_line. Without a scope only published
  comments are loaded: drafts never leave through a caller that forgot to
  pass one.
  """
  def get_by_token(token, scope \\ %Scope{}) do
    review =
      Repo.one(
        from r in Review,
          where: r.token == ^token,
          preload: [
            :user,
            comments: ^root_comments_query(scope)
          ]
      )

    case review do
      nil -> nil
      r -> Map.put(r, :files, get_current_files(r))
    end
  end

  defp get_current_files(review) do
    Repo.all(
      from s in ReviewRoundSnapshot,
        where: s.review_id == ^review.id and s.round_number == ^review.review_round,
        order_by: [asc: s.position]
    )
  end

  @doc """
  Touch last_activity_at if it is older than 1 hour, to avoid a DB write on every page load.
  """
  def touch_last_activity(%Review{id: id, last_activity_at: last_at}) do
    one_hour_ago = DateTime.add(DateTime.utc_now(), -3600, :second) |> DateTime.truncate(:second)

    if DateTime.before?(last_at, one_hour_ago) do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      Repo.update_all(from(r in Review, where: r.id == ^id), set: [last_activity_at: now])
    end

    :ok
  end

  @doc """
  List the top-level comments of a review that `scope` may see (see
  `visible_comments/2`), with replies, ordered by start_line. Without a scope
  only published comments are returned.
  """
  def list_comments(review, scope \\ %Scope{})

  def list_comments(%Review{id: id}, scope), do: list_comments(id, scope)

  def list_comments(review_id, %Scope{} = scope) when is_binary(review_id) do
    Repo.all(from c in root_comments_query(scope), where: c.review_id == ^review_id)
  end

  defp root_comments_query(%Scope{} = scope) do
    from(c in Comment,
      where: is_nil(c.parent_id),
      order_by: [asc: c.start_line, asc: c.end_line, asc: c.inserted_at],
      preload: [:user, replies: [:user]]
    )
    |> visible_comments(scope)
  end

  @doc """
  Narrows a `Crit.Comment` query to the rows `scope` may read: every
  published comment, plus the scope's own drafts (`pending = true`). A draft
  is visible only to its author until the author submits a response.

  Every reader of comments goes through this (the review page, the comments
  API, exports, the share-payload carry-forward excepted, which works on
  rows, not readers). Anonymous visitors can't write drafts, so they see
  published comments only. Replies are never pending; they are hidden with
  their draft parent because readers load replies through visible roots.
  """
  def visible_comments(query, %Scope{service_account: %ServiceAccount{id: sa_id}}) do
    where(query, [c], not c.pending or c.service_account_id == ^sa_id)
  end

  def visible_comments(query, %Scope{user: %User{id: user_id}}) do
    where(query, [c], not c.pending or c.user_id == ^user_id)
  end

  def visible_comments(query, %Scope{}), do: where(query, [c], not c.pending)

  # Single-row lookups (reply, resolve) treat a draft `scope` didn't write
  # as missing.
  defp check_not_hidden_draft(%Comment{pending: false}, _scope), do: :ok

  defp check_not_hidden_draft(%Comment{} = comment, %Scope{} = scope) do
    if own_draft?(scope, comment), do: :ok, else: {:error, :not_found}
  end

  defp own_draft?(%Scope{service_account: %ServiceAccount{id: sa_id}}, %Comment{} = c),
    do: c.service_account_id == sa_id

  defp own_draft?(%Scope{user: %User{id: user_id}}, %Comment{} = c), do: c.user_id == user_id
  defp own_draft?(%Scope{}, %Comment{}), do: false

  @doc """
  Create a comment for a review within the given scope.

  Anonymous scope (`scope.user == nil`) → `user_id = nil`,
  `author_identity = scope.identity`.
  Authenticated scope → `user_id = scope.user.id`, `author_identity = nil`.

  The comment is saved against the review's current round, read from the
  database: the `review` passed in may be a stale copy (a LiveView socket
  loaded before the author shared a new round).

  Opts:
    * `:file_path` — file path the comment is anchored to
    * `:rendered_round` — the round the client showed when the reader picked
      the lines. If it is not the current round, a line comment is rejected
      with `{:error, :stale_round}`: its line numbers point into the old text.
      Comments with no line numbers (file/review scope, or a preview DOM
      anchor) are saved. Omit it to skip the check.
    * `:pending` — save a draft, visible only to its author until they submit
      a response (`submit_response/3`). Only callers that can respond (see
      `can_respond?/1`) may write drafts; others get `{:error, :cannot_respond}`.
      Drafts send no notifications.
  """
  def create_comment(%Scope{} = scope, %Review{} = review, attrs, opts \\ []) do
    with :ok <- check_comment_policy(scope, review),
         :ok <- check_draft_author(scope, Keyword.get(opts, :pending, false)) do
      do_create_comment(scope, review, attrs, opts)
    end
  end

  defp check_draft_author(_scope, false), do: :ok

  defp check_draft_author(scope, true) do
    if can_respond?(scope), do: :ok, else: {:error, :cannot_respond}
  end

  defp do_create_comment(%Scope{} = scope, %Review{} = review, attrs, opts) do
    rendered_round = Keyword.get(opts, :rendered_round)

    Ecto.Multi.new()
    |> Ecto.Multi.run(:review, fn repo, _ -> lock_current_round(repo, review) end)
    |> Ecto.Multi.run(:round_check, fn _repo, %{review: current} ->
      check_rendered_round(current, attrs, rendered_round)
    end)
    |> Ecto.Multi.insert(:comment, fn %{review: current} ->
      new_comment_changeset(scope, current, attrs, opts)
    end)
    |> Ecto.Multi.run(:statistics, &Statistics.increment_comment/2)
    |> Repo.transaction()
    |> case do
      {:ok, %{comment: %Comment{pending: true} = comment}} ->
        {:ok, comment}

      {:ok, %{comment: comment, review: current}} ->
        Notifications.record_activity(scope, current, comment)
        {:ok, comment}

      {:error, :round_check, :stale_round, _changes} ->
        {:error, :stale_round}

      {:error, :comment, changeset, _changes} ->
        {:error, changeset}
    end
  end

  # FOR SHARE holds off an upsert that would bump the round until this insert
  # commits, and waits for one already in progress. The upsert takes the row
  # FOR UPDATE before it reads comments, so it either sees this comment (and
  # carries it forward) or has already moved the round (and the check below
  # rejects stale lines).
  defp lock_current_round(repo, %Review{id: id} = review) do
    query = from r in Review, where: r.id == ^id, select: r.review_round, lock: "FOR SHARE"

    case repo.one(query) do
      nil -> {:ok, review}
      round -> {:ok, %{review | review_round: round}}
    end
  end

  defp check_rendered_round(_review, _attrs, nil), do: {:ok, :unchecked}

  defp check_rendered_round(%Review{review_round: current}, attrs, rendered) do
    if rendered != current and line_anchored?(attrs),
      do: {:error, :stale_round},
      else: {:ok, :current}
  end

  # Line numbers only mean something for the round they were picked in.
  defp line_anchored?(attrs) do
    (attrs["scope"] || "line") == "line" and is_nil(attrs["dom_anchor"])
  end

  defp new_comment_changeset(%Scope{} = scope, %Review{} = review, attrs, opts) do
    user_id = Scope.user_id(scope)
    file_path = Keyword.get(opts, :file_path)

    %Comment{}
    |> Comment.create_changeset(attrs)
    |> Ecto.Changeset.put_change(:review_id, review.id)
    |> Ecto.Changeset.put_change(:author_identity, if(user_id, do: nil, else: scope.identity))
    |> Ecto.Changeset.put_change(:author_display_name, scope.display_name)
    |> Ecto.Changeset.put_change(:user_id, user_id)
    |> Ecto.Changeset.put_change(:service_account_id, Scope.service_account_id(scope))
    |> Ecto.Changeset.put_change(:review_round, review.review_round)
    |> Ecto.Changeset.put_change(:pending, Keyword.get(opts, :pending, false))
    |> then(fn cs ->
      if file_path, do: Ecto.Changeset.put_change(cs, :file_path, file_path), else: cs
    end)
    |> maybe_stamp_anchor(review)
  end

  defp check_comment_policy(_scope, %Review{comment_policy: :disallowed}),
    do: {:error, :comments_disallowed}

  # A service account is an authenticated caller.
  defp check_comment_policy(
         %Scope{user: nil, service_account: nil},
         %Review{comment_policy: :logged_in_only}
       ),
       do: {:error, :comments_require_login}

  defp check_comment_policy(_scope, _review), do: :ok

  @doc """
  Update a comment's body if the caller's scope owns it.

  Authorization rules:
    * `user_id IS NOT NULL` on the comment → must match `scope.user.id`
    * `user_id IS NULL` → must match `scope.identity`
  """
  def update_comment(%Scope{} = scope, comment_id, body) do
    case Repo.get(Comment, comment_id) do
      nil ->
        {:error, :not_found}

      %Comment{} = comment ->
        cond do
          comment_owned_by?(scope, comment) ->
            comment
            |> Comment.body_changeset(%{"body" => body})
            |> Repo.update()

          # Someone else's draft does not exist for this caller (§ 4b).
          comment.pending ->
            {:error, :not_found}

          true ->
            {:error, :unauthorized}
        end
    end
  end

  @doc """
  Delete a comment if the caller's scope owns it, or if the caller is an
  instance admin. See `update_comment/3` for ownership rules.
  """
  def delete_comment(%Scope{} = scope, comment_id) do
    case Repo.get(Comment, comment_id) do
      nil ->
        {:error, :not_found}

      %Comment{} = comment ->
        comment = Repo.preload(comment, :review)

        cond do
          comment_owned_by?(scope, comment) ->
            Repo.delete(comment)

          # Someone else's draft does not exist for this caller, admins
          # included (§ 4b): they can't see it, so they can't delete it.
          comment.pending ->
            {:error, :not_found}

          Scope.admin?(scope) or org_admin_of_review?(scope, comment.review) ->
            Repo.delete(comment)

          true ->
            {:error, :unauthorized}
        end
    end
  end

  @doc """
  Promote a review from :unlisted to :public. Only the authenticated owner
  (`scope.user.id == review.user_id`) may promote.

  Visibility is one-way: there is no `make_unlisted/2`. Per the gist model,
  the URL is the review's public identity — to "unpublish", delete and recreate.

  Returns `{:ok, review}`, `{:error, :not_found}`, `{:error, :unauthorized}`,
  `{:error, :already_public}`, or `{:error, %Ecto.Changeset{}}`.
  """
  def make_public(%Scope{} = scope, review_id) do
    with {:ok, review} <- fetch_review_for_owner(scope, review_id),
         :ok <- ensure_visibility_allowed(:public),
         :ok <- ensure_unlisted(review) do
      review
      |> Review.visibility_changeset(%{visibility: :public})
      |> Repo.update()
    end
  end

  defp ensure_unlisted(%Review{visibility: :unlisted}), do: :ok
  defp ensure_unlisted(%Review{visibility: :public}), do: {:error, :already_public}

  @doc """
  Owner-scoped update of arbitrary whitelisted attrs. The whitelist is the
  `cast` list in `Review.update_changeset/2` — unknown keys are silently dropped.

  Intentionally generic: this is the forward seam for owner-writable review
  fields. Adding a new writable column means extending `Review.update_changeset/2`'s
  cast list — no new context function required. Callers (LiveView events, API
  controllers) pass an attrs map straight through.

  Returns `{:ok, review}`, `{:error, :not_found}`, `{:error, :unauthorized}`,
  or `{:error, %Ecto.Changeset{}}`.
  """
  def update_review(%Scope{} = scope, review_id, attrs) when is_map(attrs) do
    with {:ok, review} <- fetch_review_for_owner(scope, review_id),
         :ok <- ensure_comment_policy_update_allowed(review, attrs),
         {:ok, updated} <-
           review
           |> Review.update_changeset(attrs)
           |> Repo.update() do
      maybe_broadcast_policy_changed(review, updated)
      {:ok, updated}
    end
  end

  def update_review(_scope, _id, _attrs), do: {:error, :unauthorized}

  # Broadcast cross-tab policy changes only when the value actually changed.
  # Same topic ("review:#{token}") that ReviewLive subscribes to in mount/3.
  # Uses broadcast_from(self(), ...) so the originating LV (which already
  # applied the change in handle_event) doesn't run a redundant handle_info.
  defp maybe_broadcast_policy_changed(%Review{comment_policy: old}, %Review{comment_policy: new})
       when old == new,
       do: :ok

  defp maybe_broadcast_policy_changed(_old, %Review{} = updated) do
    Phoenix.PubSub.broadcast_from(
      Crit.PubSub,
      self(),
      "review:#{updated.token}",
      {:policy_changed, updated.id, %{comment_policy: updated.comment_policy}}
    )
  end

  # Open review pages still show the old round. Tell them a newer one exists
  # (same "review:#{token}" topic as above). Sent from the API process, so a
  # plain broadcast reaches every LiveView.
  defp broadcast_round_changed(%Review{} = review) do
    Phoenix.PubSub.broadcast(
      Crit.PubSub,
      "review:#{review.token}",
      {:round_changed, review.id, review.review_round}
    )
  end

  # Another upsert bumped the round after this one read the review: the
  # snapshots just written use a round number that is no longer next. Fail
  # (the transaction rolls back) rather than write the same round twice.
  defp lock_round_for_bump(repo, %Review{id: id, review_round: expected}) do
    query =
      from r in Review, where: r.id == ^id, select: r.review_round, lock: "FOR NO KEY UPDATE"

    case repo.one(query) do
      ^expected -> {:ok, expected}
      nil -> {:error, :not_found}
      _other -> {:error, :round_conflict}
    end
  end

  defp fetch_review_for_owner(%Scope{} = scope, review_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(review_id),
         %Review{} = review <- Repo.get(Review, uuid),
         true <- scope_can_modify_review?(scope, review) do
      {:ok, review}
    else
      false -> {:error, :unauthorized}
      _ -> {:error, :not_found}
    end
  end

  # Owner-only mutation gate. A service account owns only the reviews it
  # created. Anonymous-owned reviews (`user_id: nil`) are never modifiable
  # through scope-authed paths — they're administered via their
  # `delete_token` (see `delete_by_delete_token/2`).
  defp scope_can_modify_review?(
         %Scope{service_account: %ServiceAccount{id: sa_id}},
         %Review{service_account_id: owner_sa_id}
       ),
       do: owner_sa_id == sa_id

  defp scope_can_modify_review?(%Scope{}, %Review{user_id: nil}), do: false

  defp scope_can_modify_review?(%Scope{} = scope, %Review{user_id: owner_id}) do
    case Scope.user_id(scope) do
      nil -> false
      ^owner_id -> true
      _ -> false
    end
  end

  @doc "Returns tokens of every review with `visibility: :public`, ordered by recency."
  def list_public_review_tokens do
    Repo.all(
      from r in Review,
        where: r.visibility == :public,
        order_by: [desc: r.last_activity_at],
        select: r.token
    )
  end

  defp comment_owned_by?(
         %Scope{service_account: %ServiceAccount{id: sa_id}},
         %Comment{service_account_id: comment_sa_id}
       ),
       do: comment_sa_id == sa_id

  defp comment_owned_by?(%Scope{} = scope, %Comment{user_id: nil, author_identity: ai}) do
    not is_nil(ai) and ai == scope.identity
  end

  defp comment_owned_by?(%Scope{} = scope, %Comment{user_id: uid}) do
    case Scope.user_id(scope) do
      nil -> false
      current_user_id -> uid == current_user_id
    end
  end

  @doc """
  Create a review from the share API payload within the given scope. Files is a
  list of `%{"path" => _, "content" => _}` maps.

  Opts:
    * `:cli_args` — CLI arguments associated with the share action
    * `:repo_name` — repository name shown in the review header (optional)
  """
  def create_review(
        %Scope{} = scope,
        files_attrs,
        review_round,
        comments_attrs,
        review_comments_attrs \\ [],
        opts \\ []
      ) do
    total_bytes = files_attrs |> Enum.map(&byte_size(&1["content"] || "")) |> Enum.sum()

    total_lines =
      files_attrs
      |> Enum.map(&((&1["content"] || "") |> String.split("\n") |> length()))
      |> Enum.sum()

    user_id = Scope.user_id(scope)
    service_account_id = Scope.service_account_id(scope)
    cli_args = Keyword.get(opts, :cli_args) || []
    review_type = Keyword.get(opts, :review_type) || "files"
    org_slug = Keyword.get(opts, :org) || service_account_org_slug(scope)
    explicit_visibility = Keyword.get(opts, :visibility)
    explicit_comment_policy = Keyword.get(opts, :comment_policy)

    settings = Settings.get()
    max_total_size = settings.max_document_bytes

    if total_bytes > max_total_size do
      {:error, :total_size_exceeded}
    else
      with {:ok, comment_policy} <- resolve_comment_policy(explicit_comment_policy, settings),
           {:ok, org_attrs} <- resolve_org(scope, org_slug, explicit_visibility, settings) do
        review_changeset =
          %Review{}
          |> Review.create_changeset(%{
            "review_round" => review_round || 0,
            "cli_args" => cli_args,
            "review_type" => review_type,
            "repo_name" => create_repo_name(Keyword.get(opts, :repo_name))
          })
          |> put_preview_title(review_type, cli_args)
          |> Ecto.Changeset.put_change(:comment_policy, comment_policy)
          |> then(fn cs ->
            if user_id, do: Ecto.Changeset.put_change(cs, :user_id, user_id), else: cs
          end)
          |> then(fn cs ->
            if service_account_id,
              do: Ecto.Changeset.put_change(cs, :service_account_id, service_account_id),
              else: cs
          end)
          |> then(fn cs ->
            case org_attrs do
              %{organization_id: org_id, visibility: vis} ->
                cs
                |> Ecto.Changeset.put_change(:organization_id, org_id)
                |> Ecto.Changeset.put_change(:visibility, vis)

              %{visibility: vis} ->
                Ecto.Changeset.put_change(cs, :visibility, vis)

              _ ->
                cs
            end
          end)

        do_create_review(
          review_changeset,
          files_attrs,
          comments_attrs,
          review_comments_attrs,
          Keyword.get(opts, :responses),
          scope,
          total_bytes,
          total_lines
        )
      end
    end
  end

  # Resolve org slug to org_id + visibility. Returns {:ok, map | nil} or {:error, reason}.
  defp resolve_org(_scope, nil, nil, settings) do
    case Settings.default_visibility(settings) do
      nil -> {:error, :visibility_not_allowed}
      visibility -> {:ok, %{visibility: visibility}}
    end
  end

  defp resolve_org(_scope, nil, explicit_visibility, settings) do
    visibility = Settings.normalize_visibility(explicit_visibility)

    cond do
      is_nil(visibility) -> {:error, :invalid_visibility}
      visibility == :organization -> {:error, :visibility_not_allowed}
      Settings.visibility_allowed?(visibility, settings) -> {:ok, %{visibility: visibility}}
      true -> {:error, :visibility_not_allowed}
    end
  end

  # A service account can only create reviews in its own org. Another slug
  # (existing or not) is refused the same way, so it learns nothing about
  # other orgs.
  defp resolve_org(
         %Scope{service_account: %ServiceAccount{}} = scope,
         org_slug,
         explicit_visibility,
         settings
       ) do
    if org_slug == service_account_org_slug(scope) do
      org_visibility(Scope.org_id(scope), explicit_visibility, settings)
    else
      {:error, :not_a_member}
    end
  end

  defp resolve_org(%Scope{} = scope, org_slug, explicit_visibility, settings) do
    user_id = Scope.user_id(scope)

    if is_nil(user_id) do
      {:error, :not_a_member}
    else
      case Organizations.get_organization_by_slug(org_slug) do
        {:error, :not_found} ->
          {:error, :org_not_found}

        {:ok, org} ->
          case Organizations.get_membership_for_user(org.id, user_id) do
            {:error, :not_found} ->
              {:error, :not_a_member}

            {:ok, _membership} ->
              org_visibility(org.id, explicit_visibility, settings)
          end
      end
    end
  end

  defp org_visibility(org_id, explicit_visibility, settings) do
    visibility = explicit_visibility || :organization

    cond do
      visibility == :organization and Settings.visibility_allowed?(:organization, settings) ->
        {:ok, %{organization_id: org_id, visibility: visibility}}

      visibility == :organization ->
        {:error, :visibility_not_allowed}

      is_nil(Settings.normalize_visibility(visibility)) ->
        {:error, :invalid_visibility}

      Settings.visibility_allowed?(visibility, settings) ->
        {:ok, %{organization_id: org_id, visibility: visibility}}

      true ->
        {:error, :visibility_not_allowed}
    end
  end

  defp service_account_org_slug(%Scope{service_account: %ServiceAccount{}} = scope),
    do: scope.organization.slug

  defp service_account_org_slug(%Scope{}), do: nil

  defp resolve_comment_policy(nil, settings), do: {:ok, Settings.default_comment_policy(settings)}

  defp resolve_comment_policy(raw, settings) do
    policy = Settings.normalize_comment_policy(raw)

    cond do
      is_nil(policy) -> {:error, :invalid_comment_policy}
      Settings.comment_policy_allowed?(policy, settings) -> {:ok, policy}
      true -> {:error, :comment_policy_not_allowed}
    end
  end

  defp ensure_comment_policy_update_allowed(%Review{} = review, attrs) do
    case Map.get(attrs, :comment_policy) || Map.get(attrs, "comment_policy") do
      nil ->
        :ok

      raw ->
        policy = Settings.normalize_comment_policy(raw)

        cond do
          is_nil(policy) -> :ok
          policy == review.comment_policy -> :ok
          Settings.comment_policy_allowed?(policy) -> :ok
          true -> {:error, :comment_policy_not_allowed}
        end
    end
  end

  defp ensure_visibility_allowed(visibility) do
    if Settings.visibility_allowed?(visibility), do: :ok, else: {:error, :visibility_not_allowed}
  end

  defp do_create_review(
         review_changeset,
         files_attrs,
         comments_attrs,
         review_comments_attrs,
         responses_attrs,
         %Scope{} = actor,
         total_bytes,
         total_lines
       ) do
    Ecto.Multi.new()
    |> Ecto.Multi.insert(
      :review,
      review_changeset
    )
    |> Ecto.Multi.run(:files, fn _repo, %{review: review} ->
      case insert_round_snapshots(review, review.review_round, files_attrs) do
        :ok -> {:ok, :ok}
        error -> error
      end
    end)
    |> Ecto.Multi.run(:comments, fn _repo, %{review: review} ->
      case insert_imported_comments(review, comments_attrs, actor) do
        :ok -> {:ok, :ok}
        error -> error
      end
    end)
    |> Ecto.Multi.run(:review_comments, fn _repo, %{review: review} ->
      case insert_imported_comments(review, review_comments_attrs, actor) do
        :ok -> {:ok, :ok}
        error -> error
      end
    end)
    |> Ecto.Multi.run(:responses, fn _repo, %{review: review} ->
      {:ok, import_responses(review, responses_attrs, actor)}
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{review: review}} ->
        comment_count = length(comments_attrs) + length(review_comments_attrs)

        Statistics.increment_review(
          length(files_attrs),
          comment_count,
          total_bytes,
          total_lines
        )

        {:ok, review}

      {:error, _step, reason, _changes} ->
        {:error, reason}
    end
  end

  @doc """
  Update an existing review identified by token+delete_token with new files and comments
  within the given scope. Appends a new round of snapshots if anything changed —
  no data is deleted.

  `review_round` in the payload is ignored. The server bumps the round when
  file content changes.

  A missing `comments` key leaves stored comments in place. When that update
  also changes file content, line comments are carried onto the new text
  (see `Crit.CommentCarryForward`). An explicit `comments` list, including
  `[]`, replaces stored comments and is saved at the line numbers it sends.

  Returns {:ok, :updated, review}, {:ok, :no_changes, review}, or {:error, reason}.
  `{:error, :round_conflict}` means another share of the same review bumped
  the round at the same time; nothing was saved and the client can retry.
  `{:error, :forbidden}` means the delete_token matched but the caller may
  not update this review (see `check_token_actor/2`).
  """
  def upsert_review(%Scope{} = scope, token, delete_token, payload) do
    with {:ok, review} <- fetch_review_for_update(token, delete_token),
         :ok <- check_token_actor(scope, review) do
      files = payload["files"] || []
      cli_args = payload["cli_args"]

      review_changes =
        if cli_args, do: %{cli_args: cli_args}, else: %{}

      # Older CLIs and plan sessions omit `repo_name`. Only a key that is
      # present (even blank, which clears it) changes the stored value. A
      # value the server does not store is dropped, keeping the old one:
      # the name is a display hint and must not fail the share.
      review_changes =
        with {:ok, raw} <- Map.fetch(payload, "repo_name"),
             {:ok, repo_name} <- Review.normalize_repo_name(raw) do
          Map.put(review_changes, :repo_name, repo_name)
        else
          :error -> review_changes
        end

      if content_changed?(review, files) do
        new_round = review.review_round + 1
        review_changes = Map.put(review_changes, :review_round, new_round)

        Ecto.Multi.new()
        |> Ecto.Multi.run(:snapshots, fn _repo, _changes ->
          case insert_round_snapshots(review, new_round, files) do
            :ok -> {:ok, :ok}
            {:error, _} = error -> error
          end
        end)
        # Lock the row before reading comments: a comment insert in flight
        # (create_comment holds it FOR SHARE) commits first and is carried
        # forward; a later one waits and sees the new round. NO KEY UPDATE
        # still lets replies and snapshots take their FK key-share locks.
        |> Ecto.Multi.run(:lock, fn repo, _changes ->
          lock_round_for_bump(repo, review)
        end)
        |> Ecto.Multi.run(:comments, fn _repo, _changes ->
          case apply_comment_payload(review, payload, files, scope) do
            :ok -> {:ok, :ok}
            {:error, _} = error -> error
          end
        end)
        |> Ecto.Multi.run(:responses, fn _repo, _changes ->
          # Clamped to the round this share creates.
          {:ok,
           import_responses(%{review | review_round: new_round}, payload["responses"], scope)}
        end)
        |> Ecto.Multi.update(:review, upsert_review_changeset(review, review_changes, cli_args))
        |> Repo.transaction()
        |> case do
          {:ok, %{review: updated}} ->
            total_bytes = files |> Enum.map(&byte_size(&1["content"] || "")) |> Enum.sum()

            total_lines =
              files
              |> Enum.map(&((&1["content"] || "") |> String.split("\n") |> length()))
              |> Enum.sum()

            Statistics.increment_content(length(files), total_bytes, total_lines)
            broadcast_round_changed(updated)
            {:ok, :updated, updated}

          {:error, _step, reason, _changes} ->
            {:error, reason}
        end
      else
        multi =
          Ecto.Multi.new()
          |> Ecto.Multi.run(:view_hints, fn _repo, _changes ->
            {:ok, refresh_view_hints(review, files)}
          end)

        multi =
          multi
          |> Ecto.Multi.run(:comments, fn _repo, _changes ->
            case apply_comment_payload(review, payload, files, scope) do
              :ok -> {:ok, :ok}
              {:error, _} = error -> error
            end
          end)
          |> Ecto.Multi.run(:responses, fn _repo, _changes ->
            {:ok, import_responses(review, payload["responses"], scope)}
          end)

        multi =
          if review_changes != %{} do
            Ecto.Multi.update(
              multi,
              :review,
              upsert_review_changeset(review, review_changes, cli_args)
            )
          else
            multi
          end

        multi
        |> Repo.transaction()
        |> case do
          {:ok, %{review: updated}} -> {:ok, :no_changes, updated}
          {:ok, _} -> {:ok, :no_changes, review}
          {:error, _step, reason, _changes} -> {:error, reason}
        end
      end
    end
  end

  # `repo_name` is a display hint: a value the server does not store is
  # dropped instead of failing the share.
  defp create_repo_name(raw) do
    case Review.normalize_repo_name(raw) do
      {:ok, repo_name} -> repo_name
      :error -> nil
    end
  end

  # A preview title is fixed once set, but a preview first shared without one
  # (older CLI, or no usable cli_args) gets it backfilled on its next upsert.
  defp upsert_review_changeset(%Review{title: title} = review, review_changes, cli_args)
       when title in [nil, ""] do
    review
    |> Review.update_changeset(review_changes)
    |> put_preview_title(review.review_type, cli_args)
  end

  defp upsert_review_changeset(review, review_changes, _cli_args) do
    Review.update_changeset(review, review_changes)
  end

  @doc """
  Second gate for `delete_token`-authorised mutations (upsert, delete), run
  after the token matched:

    * A service account may only act on reviews it created.
    * A review created by a service account needs that service account's
      bearer token; its `delete_token` alone is refused.

  Returns `:ok` or `{:error, :forbidden}`.
  """
  def check_token_actor(%Scope{service_account: %ServiceAccount{id: sa_id}}, %Review{} = review) do
    if review.service_account_id == sa_id, do: :ok, else: {:error, :forbidden}
  end

  def check_token_actor(%Scope{}, %Review{service_account_id: nil}), do: :ok
  def check_token_actor(%Scope{}, %Review{}), do: {:error, :forbidden}

  defp fetch_review_for_update(token, delete_token) do
    case Repo.one(from r in Review, where: r.token == ^token) do
      nil -> {:error, :not_found}
      %{delete_token: ^delete_token} = review -> {:ok, review}
      _ -> {:error, :unauthorized}
    end
  end

  # `lang` and `file_type` are display hints: a value this server does not
  # understand (a newer CLI's file_type, an oversized lang) drops to nil so the
  # file falls back to extension detection instead of failing the share.
  defp normalize_lang(lang) when is_binary(lang) do
    lang = String.trim(lang)

    # Grammar names are short ASCII identifiers (`nginx`, `c++`, `objective-c`).
    # A strict pattern keeps junk out of the column and bounds the byte length,
    # which `String.length/1` (graphemes) would not.
    if Regex.match?(~r/\A[A-Za-z0-9_+#.\-]+\z/, lang) and
         byte_size(lang) <= ReviewRoundSnapshot.lang_max_length(),
       do: lang,
       else: nil
  end

  defp normalize_lang(_), do: nil

  defp normalize_file_type(file_type) do
    if file_type in ReviewRoundSnapshot.file_types(), do: file_type, else: nil
  end

  defp view_hints(file_attrs) do
    {normalize_lang(file_attrs["lang"]), normalize_file_type(file_attrs["file_type"])}
  end

  # Hints changed without content (the user edited their `languages` config,
  # or a newer CLI re-shares a review an older one created): update the current
  # round's rows in place rather than opening a round with no content change.
  defp refresh_view_hints(review, new_files) do
    hints = Map.new(new_files, fn f -> {f["path"], view_hints(f)} end)

    review
    |> get_current_files()
    |> Enum.each(fn snapshot ->
      case Map.fetch(hints, snapshot.file_path) do
        {:ok, {lang, file_type}}
        when lang != snapshot.lang or file_type != snapshot.file_type ->
          Repo.update_all(from(s in ReviewRoundSnapshot, where: s.id == ^snapshot.id),
            set: [lang: lang, file_type: file_type]
          )

        _ ->
          :ok
      end
    end)
  end

  defp content_changed?(review, new_files) do
    current =
      get_current_files(review)
      |> Map.new(fn f ->
        {f.file_path, {:crypto.hash(:sha256, f.content), f.generated == true}}
      end)

    incoming =
      new_files
      |> Map.new(fn f ->
        {f["path"], {:crypto.hash(:sha256, f["content"] || ""), f["generated"] == true}}
      end)

    current != incoming
  end

  # Missing `comments` keeps the stored rows. A content change then slides
  # line comments onto the new file. A present list, including [], replaces
  # the published comments. Drafts are never in a payload (the CLI can't see
  # them), so they are kept either way and slide onto the new file like
  # stored comments do (D11).
  defp apply_comment_payload(review, payload, files, %Scope{} = actor) do
    if is_list(payload["comments"]) do
      with :ok <- replace_comments(review, payload["comments"], actor, files) do
        # Drafts, and for a service account the comments it may not change,
        # were kept: move their lines onto the new text.
        carry_stored_comments(review, files, kept_by: actor)
      end
    else
      carry_stored_comments(review, files)
    end
  end

  defp carry_stored_comments(review, new_files, opts \\ []) do
    old_by_path =
      review
      |> get_current_files()
      |> Map.new(fn file -> {file.file_path, file.content} end)

    new_by_path = Map.new(new_files, fn file -> {file["path"], file["content"] || ""} end)

    query = from c in Comment, where: c.review_id == ^review.id and is_nil(c.parent_id)

    query =
      case opts[:kept_by] do
        nil -> query
        actor -> where(query, ^kept_filter(actor))
      end

    comments = Repo.all(query)

    case Enum.reduce_while(comments, {:ok, %{}}, fn comment, {:ok, maps} ->
           case carry_comment(comment, old_by_path, new_by_path, maps) do
             {:ok, maps} -> {:cont, {:ok, maps}}
             {:error, _} = error -> {:halt, error}
           end
         end) do
      {:ok, _maps} -> :ok
      {:error, _} = error -> error
    end
  end

  defp carry_comment(%Comment{scope: scope}, _old_by_path, _new_by_path, maps)
       when scope in ["file", "review"],
       do: {:ok, maps}

  defp carry_comment(%Comment{dom_anchor: dom}, _old_by_path, _new_by_path, maps)
       when not is_nil(dom),
       do: {:ok, maps}

  defp carry_comment(%Comment{} = comment, old_by_path, new_by_path, maps) do
    {old, new} = file_contents_for(comment.file_path, old_by_path, new_by_path)

    if is_nil(old) or is_nil(new) do
      {:ok, maps}
    else
      anchor =
        present_anchor(comment.anchor) ||
          present_anchor(
            CommentCarryForward.extract_anchor(old, comment.start_line, comment.end_line)
          )

      {line_map, maps} = cached_line_map(maps, old, new)

      {start_line, end_line, drifted} =
        CommentCarryForward.place(
          old,
          new,
          comment.start_line,
          comment.end_line,
          anchor,
          line_map
        )

      attrs = %{start_line: start_line, end_line: end_line, drifted: drifted, anchor: anchor}

      if attrs.start_line == comment.start_line and attrs.end_line == comment.end_line and
           attrs.drifted == comment.drifted and attrs.anchor == comment.anchor do
        {:ok, maps}
      else
        case comment |> Ecto.Changeset.change(attrs) |> Repo.update() do
          {:ok, _} -> {:ok, maps}
          {:error, changeset} -> {:error, changeset}
        end
      end
    end
  end

  defp cached_line_map(maps, old, new) do
    case Map.fetch(maps, {old, new}) do
      {:ok, line_map} ->
        {line_map, maps}

      :error ->
        line_map = CommentCarryForward.line_map(old, new)
        {line_map, Map.put(maps, {old, new}, line_map)}
    end
  end

  defp maybe_stamp_anchor(changeset, review) do
    scope = Ecto.Changeset.get_field(changeset, :scope) || "line"
    dom = Ecto.Changeset.get_field(changeset, :dom_anchor)

    if scope == "line" and is_nil(dom) and
         is_nil(present_anchor(Ecto.Changeset.get_field(changeset, :anchor))) do
      extracted =
        CommentCarryForward.extract_anchor(
          current_file_content(review, Ecto.Changeset.get_field(changeset, :file_path)) || "",
          Ecto.Changeset.get_field(changeset, :start_line),
          Ecto.Changeset.get_field(changeset, :end_line)
        )

      case present_anchor(extracted) do
        nil -> changeset
        text -> Ecto.Changeset.put_change(changeset, :anchor, text)
      end
    else
      changeset
    end
  end

  defp current_file_content(review, file_path) do
    files = get_current_files(review)

    cond do
      is_binary(file_path) and file_path != "" ->
        Enum.find_value(files, fn file ->
          if file.file_path == file_path, do: file.content
        end)

      length(files) == 1 ->
        hd(files).content

      true ->
        nil
    end
  end

  # A line comment on a one-file review may have no file_path. It still
  # belongs to that file.
  defp file_contents_for(file_path, old_by_path, new_by_path)
       when is_binary(file_path) and file_path != "" do
    {Map.get(old_by_path, file_path), Map.get(new_by_path, file_path)}
  end

  defp file_contents_for(_file_path, old_by_path, new_by_path)
       when map_size(old_by_path) == 1 and map_size(new_by_path) == 1 do
    {[old], [new]} = {Map.values(old_by_path), Map.values(new_by_path)}
    {old, new}
  end

  defp file_contents_for(_file_path, _old_by_path, _new_by_path), do: {nil, nil}

  defp present_anchor(anchor) when is_binary(anchor) and anchor != "", do: anchor
  defp present_anchor(_), do: nil

  defp replacement_anchor(attrs, existing, scope, files_by_path) do
    cond do
      present_anchor(attrs["anchor"]) ->
        attrs["anchor"]

      existing && present_anchor(existing.anchor) ->
        existing.anchor

      scope == "line" ->
        present_anchor(
          CommentCarryForward.extract_anchor(
            Map.get(files_by_path, attrs["file"]) || "",
            attrs["start_line"],
            attrs["end_line"]
          )
        )

      true ->
        nil
    end
  end

  defp replacement_drifted(attrs, existing, scope, anchor, files_by_path) do
    dom = attrs["dom_anchor"] || (existing && existing.dom_anchor)

    cond do
      scope != "line" or not is_nil(dom) ->
        false

      Map.has_key?(attrs, "drifted") ->
        attrs["drifted"] in [true, "true"]

      true ->
        CommentCarryForward.drifted_at?(
          Map.get(files_by_path, attrs["file"]) || "",
          attrs["start_line"],
          attrs["end_line"],
          anchor
        )
    end
  end

  # Re-share path with an explicit `comments` list.
  #
  # A payload comment that names a stored comment updates that row in place,
  # so it keeps its id, its author, its response link and its draft flag.
  # Stored comments that no payload entry names are deleted, and payload
  # entries that name nothing are inserted. A payload entry names a stored
  # comment by, in order:
  #
  #   1. `web_id`: the crit-web comment id. `crit fetch` keeps it for
  #      comments pulled from the web. Only ids of this review's comments
  #      count; an id from another review names nothing.
  #   2. `external_id`: the CLI's own id, stored when the CLI shared it.
  #
  # Each stored comment is named at most once (the first entry wins). A reply
  # matches the same way, but only among the stored replies of the comment
  # its parent named. See `update_matched_comment/3` for what a match may
  # change.
  defp replace_comments(review, new_comments, %Scope{} = actor, new_files) do
    files_by_path = Map.new(new_files, fn file -> {file["path"], file["content"] || ""} end)

    # Drafts and the replies under them are never in a payload (the CLI
    # can't see them): they are not matched, changed or deleted here.
    draft_ids = from(d in Comment, where: d.review_id == ^review.id and d.pending, select: d.id)

    stored =
      Repo.all(
        from c in Comment,
          where: c.review_id == ^review.id and not c.pending,
          where: is_nil(c.parent_id) or c.parent_id not in subquery(draft_ids)
      )

    # A service account may only change what it wrote (comments and
    # replies). Everything else on the review is kept as it is, whatever
    # the payload says about it.
    foreign = foreign_comments(review, actor)
    index = match_index(Enum.reject(stored, &Map.has_key?(foreign, &1.id)))

    {plan, _named} =
      Enum.map_reduce(new_comments, MapSet.new(), &plan_comment(&1, &2, foreign, index))

    Repo.delete_all(
      from c in Comment,
        where:
          c.review_id == ^review.id and c.id not in ^matched_ids(plan) and not c.pending and
            (is_nil(c.parent_id) or c.parent_id not in subquery(draft_ids)),
        where: ^replaceable_filter(actor)
    )

    # Reply external_ids are the local CLI reply IDs; assumed unique within a
    # review (CLI stamps `rp_<random>` per reply). A reply that is inserted
    # anew still keeps the author of the stored reply with its external_id.
    ctx = %{
      review: review,
      actor: actor,
      files_by_path: files_by_path,
      replies_by_external_id:
        for(c <- stored, c.parent_id, c.external_id, into: %{}, do: {c.external_id, c})
    }

    Enum.reduce_while(plan, :ok, fn step, :ok ->
      case apply_comment_step(step, ctx) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # The stored comments a payload entry may name: top-level ones by id and by
  # external_id, and replies grouped under their parent.
  defp match_index(comments) do
    {top, replies} = Enum.split_with(comments, &is_nil(&1.parent_id))

    %{
      top: candidates(top),
      replies_by_parent:
        replies |> Enum.group_by(& &1.parent_id) |> Map.new(fn {k, v} -> {k, candidates(v)} end)
    }
  end

  defp candidates(comments) do
    %{
      by_id: Map.new(comments, &{&1.id, &1}),
      by_external_id: for(c <- comments, c.external_id, into: %{}, do: {c.external_id, c})
    }
  end

  defp plan_comment(attrs, named, foreign, index) do
    replies = attrs["replies"] || []

    case foreign_match(foreign, attrs) do
      %Comment{parent_id: nil} = kept ->
        # Kept as is; only the service account's own replies under it come
        # from the payload.
        replies = Enum.reject(replies, &foreign_match(foreign, &1))
        {reply_steps, named} = plan_replies(replies, kept, named, index)
        {{:kept, kept, reply_steps}, named}

      _ ->
        case match_stored(attrs, index.top, named) do
          nil ->
            {reply_steps, named} = plan_replies(replies, nil, named, index)
            {{:insert, attrs, reply_steps}, named}

          stored ->
            {reply_steps, named} =
              plan_replies(replies, stored, MapSet.put(named, stored.id), index)

            {{:update, stored, attrs, reply_steps}, named}
        end
    end
  end

  defp plan_replies(replies, parent, named, index) do
    candidates =
      (parent && Map.get(index.replies_by_parent, parent.id)) ||
        %{by_id: %{}, by_external_id: %{}}

    Enum.map_reduce(replies, named, fn attrs, named ->
      case match_stored(attrs, candidates, named) do
        nil -> {{:insert, attrs}, named}
        stored -> {{:update, stored, attrs}, MapSet.put(named, stored.id)}
      end
    end)
  end

  defp match_stored(attrs, candidates, named) when is_map(attrs) do
    [{attrs["web_id"], candidates.by_id}, {attrs["external_id"], candidates.by_external_id}]
    |> Enum.find_value(fn
      {key, by_key} when is_binary(key) ->
        case Map.get(by_key, key) do
          %Comment{id: id} = stored -> if MapSet.member?(named, id), do: nil, else: stored
          nil -> nil
        end

      _ ->
        nil
    end)
  end

  defp match_stored(_attrs, _candidates, _named), do: nil

  defp matched_ids(plan) do
    Enum.flat_map(plan, fn
      {:update, stored, _attrs, replies} -> [stored.id | reply_ids(replies)]
      {:kept, _kept, replies} -> reply_ids(replies)
      {:insert, _attrs, _replies} -> []
    end)
  end

  defp reply_ids(steps), do: for({:update, stored, _attrs} <- steps, do: stored.id)

  defp apply_comment_step({:kept, kept, replies}, ctx), do: apply_reply_steps(kept, replies, ctx)

  defp apply_comment_step({:update, stored, attrs, replies}, ctx) do
    with {:ok, comment} <- update_matched_comment(stored, attrs, ctx) do
      apply_reply_steps(comment, replies, ctx)
    end
  end

  defp apply_comment_step({:insert, attrs, replies}, ctx) do
    with {:ok, comment} <- insert_payload_comment(ctx.review, attrs, ctx.actor, ctx.files_by_path) do
      apply_reply_steps(comment, replies, ctx)
    end
  end

  defp apply_reply_steps(parent, steps, ctx) do
    Enum.reduce_while(steps, :ok, fn step, :ok ->
      result =
        case step do
          {:update, stored, attrs} -> update_matched_reply(stored, attrs, ctx.actor)
          {:insert, attrs} -> insert_reply(parent, attrs, ctx.actor, ctx.replies_by_external_id)
        end

      case result do
        {:ok, _} -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # A matched comment never takes author fields from the payload: user_id,
  # service_account_id, author_identity and the display name stay, and so do
  # `response_id` and `pending`. Its place in the file (lines, anchor, quote)
  # and `resolved` come from the payload, since the CLI moves comments onto
  # new text and resolves them. The body comes from the payload only when the
  # caller wrote the comment; someone else's words stay as they wrote them.
  defp update_matched_comment(%Comment{} = stored, attrs, ctx) do
    scope = attrs["scope"] || infer_scope(attrs)
    anchor = replacement_anchor(attrs, stored, scope, ctx.files_by_path)

    params = %{
      "start_line" => attrs["start_line"],
      "end_line" => attrs["end_line"],
      "file_path" => attrs["file"],
      "quote" => attrs["quote"],
      "quote_offset" => attrs["quote_offset"],
      "anchor" => anchor,
      "drifted" => replacement_drifted(attrs, stored, scope, anchor, ctx.files_by_path),
      "resolved" => attrs["resolved"] || false,
      "resolved_round" => attrs["resolved_round"],
      "scope" => scope,
      "dom_anchor" => attrs["dom_anchor"] || stored.dom_anchor
    }

    params =
      if own_comment?(stored, ctx.actor) do
        Map.merge(params, %{
          "body" => attrs["body"],
          "review_round" => attrs["review_round"] || 1,
          "external_id" => attrs["external_id"] || stored.external_id
        })
      else
        params
      end

    stored
    |> Comment.create_changeset(params)
    |> Repo.update()
  end

  # A matched reply keeps its author; the caller's own reply takes the
  # payload body.
  defp update_matched_reply(%Comment{} = stored, attrs, actor) do
    if own_comment?(stored, actor) do
      stored
      |> Comment.body_changeset(attrs)
      |> Ecto.Changeset.put_change(:external_id, attrs["external_id"] || stored.external_id)
      |> Repo.update()
    else
      {:ok, stored}
    end
  end

  # Whether `actor` wrote the stored comment. A service account wrote only
  # what carries its id. A user wrote what carries their user id. A comment
  # without a verified author counts as the caller's when the CLI imported it
  # (the "imported" sentinel: the sharer's own comments, shared anonymously)
  # or when the caller is the same anonymous visitor.
  defp own_comment?(%Comment{} = comment, %Scope{service_account: %ServiceAccount{id: sa_id}}),
    do: comment.service_account_id == sa_id

  defp own_comment?(%Comment{service_account_id: sa_id}, _actor) when not is_nil(sa_id),
    do: false

  defp own_comment?(%Comment{user_id: uid}, %Scope{} = actor) when not is_nil(uid),
    do: uid == Scope.user_id(actor)

  defp own_comment?(%Comment{author_identity: "imported"}, _actor), do: true

  defp own_comment?(%Comment{author_identity: identity}, %Scope{identity: identity})
       when is_binary(identity),
       do: true

  defp own_comment?(%Comment{}, _actor), do: false

  # Comments (and replies) on `review` that `actor` may not change through a
  # share payload: for a service account, everything it didn't write. People
  # (the sharer) may replace every comment, as before.
  defp foreign_comments(review, %Scope{service_account: %ServiceAccount{id: sa_id}}) do
    from(c in Comment,
      where: c.review_id == ^review.id and not c.pending,
      where: is_nil(c.service_account_id) or c.service_account_id != ^sa_id
    )
    |> Repo.all()
    |> Enum.flat_map(fn c ->
      [{c.id, c} | if(c.external_id, do: [{c.external_id, c}], else: [])]
    end)
    |> Map.new()
  end

  defp foreign_comments(_review, %Scope{}), do: %{}

  defp replaceable_filter(%Scope{service_account: %ServiceAccount{id: sa_id}}),
    do: dynamic([c], c.service_account_id == ^sa_id)

  defp replaceable_filter(%Scope{}), do: dynamic(true)

  # The comments a replace left in place: drafts, and for a service account
  # the comments it didn't write.
  defp kept_filter(%Scope{service_account: %ServiceAccount{id: sa_id}}),
    do:
      dynamic(
        [c],
        c.pending or is_nil(c.service_account_id) or c.service_account_id != ^sa_id
      )

  defp kept_filter(%Scope{}), do: dynamic([c], c.pending)

  # A payload entry names a stored comment by its `web_id` (the crit-web id
  # that `crit fetch` keeps), its `external_id`, or an `id` equal to the
  # crit-web id. `foreign` holds only this review's comments, so an id from
  # another review names nothing.
  defp foreign_match(foreign, _attrs) when map_size(foreign) == 0, do: nil

  defp foreign_match(foreign, attrs) when is_map(attrs) do
    Enum.find_value([attrs["web_id"], attrs["external_id"], attrs["id"]], fn
      key when is_binary(key) -> Map.get(foreign, key)
      _ -> nil
    end)
  end

  defp foreign_match(_foreign, _attrs), do: nil

  # A payload comment that names no stored comment: a new row, attributed
  # from the bearer token alone.
  defp insert_payload_comment(review, attrs, actor, files_by_path) do
    scope = attrs["scope"] || infer_scope(attrs)
    author = resolve_attribution(nil, attrs, actor)
    anchor = replacement_anchor(attrs, nil, scope, files_by_path)

    %Comment{}
    |> Comment.create_changeset(%{
      "start_line" => attrs["start_line"],
      "end_line" => attrs["end_line"],
      "body" => attrs["body"],
      "file_path" => attrs["file"],
      "quote" => attrs["quote"],
      "quote_offset" => attrs["quote_offset"],
      "anchor" => anchor,
      "drifted" => replacement_drifted(attrs, nil, scope, anchor, files_by_path),
      "review_round" => attrs["review_round"] || 1,
      "resolved" => attrs["resolved"] || false,
      "resolved_round" => attrs["resolved_round"],
      "scope" => scope,
      "external_id" => attrs["external_id"],
      "dom_anchor" => attrs["dom_anchor"]
    })
    |> Ecto.Changeset.put_change(:review_id, review.id)
    |> put_author(author)
    |> Repo.insert()
  end

  # Decide the author of a comment arriving via the share API: a map of
  # user_id, service_account_id, author_identity and author_display_name.
  #
  # A comment matched on re-share is updated in place and never reaches this
  # function (see `replace_comments/4`). `existing` is set only for a reply
  # that is inserted anew while a stored reply has its external_id (its old
  # parent was not matched). That stored row's author wins outright: the
  # current sharer cannot take over a comment someone else wrote, and an
  # unverified row (anonymous or imported) keeps what it had.
  #
  # A service-account sharer owns every new comment in its payload. Its name
  # is always "<name>[bot]" from the service account record; the payload's
  # author name and user_id are ignored, so a bot can't pose as a person.
  #
  # Otherwise, the only attribution the server trusts is the bearer token.
  # The payload's per-comment user_id is treated as intent only:
  #   * empty → anonymous (NULL), even when the request is authenticated.
  #     Lets users who logged in mid-flow share earlier anonymous comments
  #     without retroactively claiming them.
  #   * matches the bearer user's id → write the verified id.
  #   * any other value → treated as a spoof attempt; we have no row to
  #     roundtrip-match against, so we drop to NULL.
  #
  # Anonymous requests always end up with NULL user_id and the legacy
  # "imported" sentinel in author_identity (kept as a back-compat contract
  # for the Go CLI on unauthenticated shares).
  defp resolve_attribution(%Comment{user_id: uid} = existing, _attrs, _actor)
       when not is_nil(uid),
       do: author(user_id: uid, display_name: existing.author_display_name)

  defp resolve_attribution(%Comment{service_account_id: sa_id} = existing, _attrs, _actor)
       when not is_nil(sa_id),
       do: author(service_account_id: sa_id, display_name: existing.author_display_name)

  defp resolve_attribution(%Comment{} = existing, _attrs, _actor),
    do: author(identity: existing.author_identity, display_name: existing.author_display_name)

  defp resolve_attribution(
         nil,
         _attrs,
         %Scope{service_account: %ServiceAccount{id: sa_id}} = actor
       ),
       do: author(service_account_id: sa_id, display_name: actor.display_name)

  defp resolve_attribution(_existing, attrs, %Scope{} = actor) do
    current_user_id = Scope.user_id(actor)
    # "[bot]" marks service accounts; a person's payload can't claim it.
    display_name =
      DisplayName.strip_bot_suffix(attrs["author_display_name"] || attrs["author"])

    payload_user_id = attrs["user_id"]

    if current_user_id && !blank?(payload_user_id) && payload_user_id == current_user_id,
      do: author(user_id: current_user_id, display_name: display_name),
      else: author(identity: "imported", display_name: display_name)
  end

  defp author(fields) do
    %{
      user_id: fields[:user_id],
      service_account_id: fields[:service_account_id],
      author_identity: fields[:identity],
      author_display_name: fields[:display_name]
    }
  end

  # The display name is put after the changeset's casts on purpose: a
  # service account's "<name>[bot]" comes from the server, not the payload.
  defp put_author(changeset, author) do
    changeset
    |> Ecto.Changeset.put_change(:user_id, author.user_id)
    |> Ecto.Changeset.put_change(:service_account_id, author.service_account_id)
    |> Ecto.Changeset.put_change(:author_identity, author.author_identity)
    |> Ecto.Changeset.put_change(:author_display_name, author.author_display_name)
    |> Ecto.Changeset.validate_length(:author_display_name, max: 40)
  end

  defp blank?(nil), do: true
  defp blank?(""), do: true
  defp blank?(_), do: false

  defp insert_round_snapshots(review, round_number, files_attrs) do
    Enum.with_index(files_attrs)
    |> Enum.reduce_while(:ok, fn {file_attrs, idx}, :ok ->
      status = file_attrs["status"] || "modified"

      result =
        %ReviewRoundSnapshot{}
        |> ReviewRoundSnapshot.changeset(%{
          "file_path" => file_attrs["path"],
          "content" => file_attrs["content"] || "",
          "round_number" => round_number,
          "position" => idx,
          "status" => status,
          "generated" => file_attrs["generated"] == true,
          "encoding" => file_attrs["encoding"],
          "lang" => normalize_lang(file_attrs["lang"]),
          "file_type" => normalize_file_type(file_attrs["file_type"])
        })
        |> Ecto.Changeset.put_change(:review_id, review.id)
        |> Repo.insert()

      case result do
        {:ok, _} -> {:cont, :ok}
        {:error, changeset} -> {:halt, {:error, changeset}}
      end
    end)
  end

  # Initial-share path (POST). No existing rows to carry forward — the rules
  # collapse to:
  #   * Authenticated → write current_user_id, clear author_identity.
  #   * Anonymous → write "imported" sentinel into author_identity, NULL user_id.
  defp insert_imported_comments(review, comments_attrs, %Scope{} = actor) do
    Enum.reduce_while(comments_attrs, :ok, fn attrs, :ok ->
      replies_attrs = attrs["replies"] || []
      scope = attrs["scope"] || infer_scope(attrs)

      # Initial-share path has no existing-by-external_id rows to carry forward,
      # but rules #5/#6/#8 still apply per-comment. Delegate to resolve_attribution
      # with `nil` existing so per-payload `user_id` intent is honored.
      author = resolve_attribution(nil, attrs, actor)

      %Comment{}
      |> Comment.create_changeset(Map.put(attrs, "scope", scope))
      |> Ecto.Changeset.put_change(:review_id, review.id)
      |> Ecto.Changeset.put_change(:file_path, attrs["file"])
      |> Ecto.Changeset.put_change(:resolved, attrs["resolved"] == true)
      |> put_author(author)
      |> Repo.insert()
      |> case do
        {:ok, comment} ->
          case insert_replies(comment, replies_attrs, actor) do
            :ok -> {:cont, :ok}
            error -> {:halt, error}
          end

        {:error, changeset} ->
          {:halt, {:error, changeset}}
      end
    end)
  end

  defp infer_scope(attrs) do
    start_line = attrs["start_line"] || 0
    file = attrs["file"]

    cond do
      is_nil(file) and start_line == 0 -> "review"
      start_line == 0 -> "file"
      true -> "line"
    end
  end

  defp insert_replies(comment, replies_attrs, %Scope{} = actor) do
    Enum.reduce_while(replies_attrs, :ok, fn attrs, :ok ->
      case insert_reply(comment, attrs, actor, %{}) do
        {:ok, _} -> {:cont, :ok}
        {:error, changeset} -> {:halt, {:error, changeset}}
      end
    end)
  end

  defp insert_reply(comment, attrs, %Scope{} = actor, existing_by_external_id) do
    external_id = attrs["external_id"]
    existing = external_id && Map.get(existing_by_external_id, external_id)

    # A stored reply with this external_id keeps its author (see
    # resolve_attribution/3), so it keeps its words too unless the caller
    # wrote it: nobody can put words under someone else's name.
    attrs =
      if existing && not own_comment?(existing, actor),
        do: Map.put(attrs, "body", existing.body),
        else: attrs

    %Comment{}
    |> Comment.reply_changeset(attrs)
    |> Ecto.Changeset.put_change(:parent_id, comment.id)
    |> Ecto.Changeset.put_change(:review_id, comment.review_id)
    |> put_author(resolve_attribution(existing, attrs, actor))
    |> Ecto.Changeset.put_change(:external_id, external_id)
    |> Repo.insert()
  end

  def create_round_snapshot(review_id, round_number, file_path, content) do
    %ReviewRoundSnapshot{}
    |> ReviewRoundSnapshot.changeset(%{
      "file_path" => file_path,
      "content" => content,
      "round_number" => round_number,
      "position" => 0
    })
    |> Ecto.Changeset.put_change(:review_id, review_id)
    |> Repo.insert()
  end

  @doc "Check whether any round snapshots exist for a given review and round."
  def has_round_snapshots?(review_id, round_number) do
    Repo.exists?(
      from s in ReviewRoundSnapshot,
        where: s.review_id == ^review_id and s.round_number == ^round_number
    )
  end

  @doc "Return a %{file_path => content} map for all snapshots at a given round (for diff display)."
  def get_round_snapshots(review_id, round_number) do
    Repo.all(
      from s in ReviewRoundSnapshot,
        where: s.review_id == ^review_id and s.round_number == ^round_number,
        select: {s.file_path, s.content}
    )
    |> Map.new()
  end

  @doc """
  Deletes all reviews whose last_activity_at is older than `days` days ago.
  Skips the demo review and reviews owned by users with `keep_reviews` set.

  Deletes in batches of `batch_size` so each transaction stays short.
  Returns {:ok, count} where count is the total number of deleted reviews.
  Cascade at the database level handles comments and review_files automatically.
  """
  def delete_inactive(days, batch_size \\ 1000)
      when is_integer(days) and days > 0 and is_integer(batch_size) and batch_size > 0 do
    cutoff = DateTime.add(DateTime.utc_now(), -days, :day)
    delete_inactive_batches(cutoff, batch_size, 0)
  end

  defp delete_inactive_batches(cutoff, batch_size, total) do
    ids_query =
      from r in Review,
        left_join: u in User,
        on: u.id == r.user_id,
        where:
          r.last_activity_at < ^cutoff and
            (is_nil(u.id) or
               fragment("COALESCE((?->>'keep_reviews')::boolean, false)", u.preferences) == false),
        select: r.id,
        limit: ^batch_size

    ids_query =
      case Application.get_env(:crit, :demo_review_token) do
        nil -> ids_query
        demo_token -> from [r, _u] in ids_query, where: r.token != ^demo_token
      end

    # Repeat the cutoff on the outer delete: if a selected review is touched
    # concurrently, Postgres re-checks this row and skips it.
    {count, _} =
      Repo.delete_all(
        from r in Review,
          where: r.id in subquery(ids_query) and r.last_activity_at < ^cutoff
      )

    if count < batch_size do
      {:ok, total + count}
    else
      delete_inactive_batches(cutoff, batch_size, total + count)
    end
  end

  @doc """
  Delete a review by its delete token, acting as `scope` (see
  `check_token_actor/2`: service-account reviews need their service
  account's bearer token).

  Returns :ok, {:error, :not_found}, {:error, :forbidden} or
  {:error, :delete_failed}.
  """
  def delete_by_delete_token(%Scope{} = scope, delete_token) do
    with %Review{} = review <- Repo.get_by(Review, delete_token: delete_token),
         :ok <- check_token_actor(scope, review) do
      case Repo.delete(review) do
        {:ok, _} -> :ok
        {:error, _changeset} -> {:error, :delete_failed}
      end
    else
      nil -> {:error, :not_found}
      {:error, :forbidden} -> {:error, :forbidden}
    end
  end

  @doc "Anonymous `delete_by_delete_token/2`."
  def delete_by_delete_token(delete_token), do: delete_by_delete_token(%Scope{}, delete_token)

  @doc """
  Returns all reviews as plain maps with comment/file counts and first file path.
  Sorted by last_activity_at descending. Does not include delete_token.
  """
  def list_reviews_with_counts do
    reviews_with_counts_query(:all) |> Repo.all()
  end

  @doc """
  Returns all reviews visible to the given user: their own reviews,
  reviews with no org, and reviews from orgs they belong to.
  Excludes reviews from orgs the user is not a member of.
  """
  def list_visible_reviews_with_counts(%Scope{user: %User{id: user_id}}) do
    reviews_with_counts_query({:visible_to, user_id}) |> Repo.all()
  end

  def list_visible_reviews_with_counts(%Scope{}), do: []

  @doc """
  Returns reviews for the authenticated user in the scope, with comment/file counts.
  Returns `[]` for an anonymous scope (no user).
  """
  def list_user_reviews_with_counts(%Scope{user: %User{id: user_id}}) do
    reviews_with_counts_query({:user, user_id}) |> Repo.all()
  end

  def list_user_reviews_with_counts(%Scope{}), do: []

  @doc """
  Paginated variant of `list_user_reviews_with_counts/1`.
  Returns `{reviews, total_count}`.
  """
  def list_user_reviews_paginated(%Scope{user: %User{id: user_id}}, opts) do
    page = Keyword.get(opts, :page, 1)
    per_page = Keyword.get(opts, :per_page, 15)
    filter = {:user, user_id}

    reviews =
      reviews_with_counts_query(filter)
      |> limit(^per_page)
      |> offset(^((page - 1) * per_page))
      |> Repo.all()

    count = count_reviews(filter)
    {reviews, count}
  end

  def list_user_reviews_paginated(%Scope{}, _opts), do: {[], 0}

  @doc "Returns reviews for an organization, with comment/file counts."
  def list_org_reviews_with_counts(org_id) do
    reviews_with_counts_query({:org, org_id}) |> Repo.all()
  end

  @doc """
  Paginated variant of `list_org_reviews_with_counts/1`.
  Returns `{reviews, total_count}`.
  """
  def list_org_reviews_paginated(org_id, opts) do
    page = Keyword.get(opts, :page, 1)
    per_page = Keyword.get(opts, :per_page, 15)
    filter = {:org, org_id}

    reviews =
      reviews_with_counts_query(filter)
      |> limit(^per_page)
      |> offset(^((page - 1) * per_page))
      |> Repo.all()

    count = count_reviews(filter)
    {reviews, count}
  end

  @doc """
  Reviews created by one service account in `org_id`, any visibility, most
  recently active first. Returns `{reviews, total_count}`.

  The caller must have checked that the viewer is an admin of `org_id` and
  that the service account belongs to it (`Crit.ServiceAccounts.list_reviews/3`).

  Each review also has `latest_response`: the newest response on its current
  round, as `%{state: atom, author_name: string | nil}` (a service account's
  name has no "[bot]"),
  or nil when nobody has responded to this round yet. One query for the page.
  """
  def list_service_account_reviews_paginated(org_id, service_account_id, opts) do
    page = Keyword.get(opts, :page, 1)
    per_page = Keyword.get(opts, :per_page, 15)
    filter = {:created_by_service_account, org_id, service_account_id}

    reviews =
      filter
      |> review_summaries_query()
      |> order_by([r], desc: r.last_activity_at, desc: r.id)
      |> limit(^per_page)
      |> offset(^((page - 1) * per_page))
      |> Repo.all()

    latest = latest_round_responses(Enum.map(reviews, & &1.id))
    reviews = Enum.map(reviews, &Map.put(&1, :latest_response, Map.get(latest, &1.id)))

    {reviews, count_reviews(filter)}
  end

  # The newest response on each review's current round, keyed by review id.
  defp latest_round_responses([]), do: %{}

  defp latest_round_responses(review_ids) do
    from(resp in ReviewResponse,
      join: r in Review,
      on: r.id == resp.review_id and resp.review_round == r.review_round,
      left_join: u in User,
      on: u.id == resp.user_id,
      left_join: sa in ServiceAccount,
      on: sa.id == resp.service_account_id,
      where: resp.review_id in ^review_ids,
      distinct: resp.review_id,
      order_by: [asc: resp.review_id, desc: resp.submitted_at, desc: resp.inserted_at],
      select:
        {resp.review_id,
         %{
           state: resp.state,
           author_name: coalesce(sa.name, u.name)
         }}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  Cursor-paginated list of reviews for the API, newest first
  (`inserted_at` desc, `id` desc).

  Without `:org`, returns the scope user's own reviews (same set as
  `list_user_reviews_paginated/2`). With `org: slug`, returns that org's
  `:organization` and `:public` reviews plus the user's own reviews in the org
  of any visibility; the user must be a member.

  Options:
    * `:org` - organization slug, or `nil`
    * `:limit` - page size, 1..500, default 50 (integer or numeric string)
    * `:after` - opaque cursor from a previous page's `next_cursor`

  Returns `{:ok, %{reviews: [map], has_more: boolean, next_cursor: binary | nil}}`,
  `{:error, :org_not_found}`, `{:error, :not_a_member}`, or
  `{:error, {:invalid_params, message}}`.
  """
  def list_reviews_page(%Scope{user: %User{id: user_id}}, opts) do
    flop_opts = [for: Review, repo: Repo]

    with {:ok, filter} <- review_page_filter(user_id, opts[:org]),
         {:ok, flop} <- validate_page_params(opts, flop_opts) do
      {reviews, meta} = Flop.run(review_summaries_query(filter), flop, flop_opts)

      {:ok,
       %{
         reviews: reviews,
         has_more: meta.has_next_page?,
         next_cursor: if(meta.has_next_page?, do: meta.end_cursor)
       }}
    end
  end

  # A service account lists only its org: the org's shared reviews plus the
  # reviews it created there. `org` may name its own org or be omitted.
  def list_reviews_page(%Scope{service_account: %ServiceAccount{id: sa_id}} = scope, opts) do
    flop_opts = [for: Review, repo: Repo]

    with {:ok, org_id} <- service_account_page_org(scope, opts[:org]),
         {:ok, flop} <- validate_page_params(opts, flop_opts) do
      filter = {:org_for_service_account, org_id, sa_id}
      {reviews, meta} = Flop.run(review_summaries_query(filter), flop, flop_opts)

      {:ok,
       %{
         reviews: reviews,
         has_more: meta.has_next_page?,
         next_cursor: if(meta.has_next_page?, do: meta.end_cursor)
       }}
    end
  end

  def list_reviews_page(%Scope{}, _opts),
    do: {:ok, %{reviews: [], has_more: false, next_cursor: nil}}

  defp service_account_page_org(scope, nil), do: {:ok, Scope.org_id(scope)}

  defp service_account_page_org(scope, slug) when is_binary(slug) do
    if slug == service_account_org_slug(scope),
      do: {:ok, Scope.org_id(scope)},
      else: {:error, :not_a_member}
  end

  defp service_account_page_org(_scope, _org), do: {:error, {:invalid_params, "org is invalid"}}

  defp review_page_filter(user_id, nil), do: {:ok, {:user, user_id}}

  defp review_page_filter(user_id, slug) when is_binary(slug) do
    with {:org, {:ok, org}} <- {:org, Organizations.get_organization_by_slug(slug)},
         {:member, {:ok, _}} <- {:member, Organizations.get_membership_for_user(org.id, user_id)} do
      {:ok, {:org_for_user, org.id, user_id}}
    else
      {:org, {:error, :not_found}} -> {:error, :org_not_found}
      {:member, {:error, :not_found}} -> {:error, :not_a_member}
    end
  end

  # e.g. `?org[]=x` arrives as a list or map.
  defp review_page_filter(_user_id, _org), do: {:error, {:invalid_params, "org is invalid"}}

  defp validate_page_params(opts, flop_opts) do
    params = %{first: opts[:limit], after: opts[:after]}

    case Flop.validate(params, flop_opts) do
      {:ok, flop} ->
        validate_cursor_id(flop)

      {:error, %Flop.Meta{errors: errors}} ->
        {:error, {:invalid_params, format_page_errors(errors)}}
    end
  end

  # Flop casts the cursor's id as :binary_id, which accepts any binary, so a
  # cursor with a non-UUID id would pass validation and then raise when the
  # query is built. Check it is a real UUID first.
  defp validate_cursor_id(%Flop{decoded_cursor: nil} = flop), do: {:ok, flop}

  defp validate_cursor_id(%Flop{decoded_cursor: %{id: id}} = flop) do
    case Ecto.UUID.cast(id) do
      {:ok, _} -> {:ok, flop}
      :error -> {:error, {:invalid_params, "after is invalid"}}
    end
  end

  defp validate_cursor_id(%Flop{} = flop), do: {:ok, flop}

  # Flop's param names differ from ours: :first is the page size.
  @page_param_names %{first: "limit", after: "after"}

  defp format_page_errors(errors) do
    Enum.map_join(errors, "; ", fn {field, messages} ->
      name = Map.get(@page_param_names, field, to_string(field))

      Enum.map_join(messages, ", ", fn {msg, opts} ->
        name <> " " <> interpolate_error(msg, opts)
      end)
    end)
  end

  defp interpolate_error(msg, opts) do
    Regex.replace(~r/%{(\w+)}/, msg, fn _, key ->
      Enum.find_value(opts, key, fn {k, v} -> if Atom.to_string(k) == key, do: to_string(v) end)
    end)
  end

  defp count_reviews(filter) do
    from(r in Review, as: :review)
    |> apply_review_filter(filter)
    |> Repo.aggregate(:count)
  end

  defp put_preview_title(changeset, review_type, ["preview", path])
       when review_type in [:preview, "preview"] and is_binary(path) do
    if String.trim(path) == "" do
      changeset
    else
      Ecto.Changeset.put_change(changeset, :title, path)
    end
  end

  defp put_preview_title(changeset, _review_type, _cli_args), do: changeset

  defp apply_review_filter(query, :all), do: query

  defp apply_review_filter(query, {:user, user_id}) do
    user_org_ids =
      from(m in Crit.Organizations.OrganizationMembership,
        where: m.user_id == ^user_id,
        select: m.organization_id
      )

    from(r in query,
      where:
        r.user_id == ^user_id and
          (is_nil(r.organization_id) or r.organization_id in subquery(user_org_ids))
    )
  end

  defp apply_review_filter(query, {:org, org_id}) do
    from(r in query,
      where: r.organization_id == ^org_id and r.visibility in [:organization, :public]
    )
  end

  # An org's shared reviews plus the user's own unlisted reviews in that org.
  # The caller must have checked membership.
  defp apply_review_filter(query, {:org_for_user, org_id, user_id}) do
    from(r in query,
      where:
        r.organization_id == ^org_id and
          (r.visibility in [:organization, :public] or r.user_id == ^user_id)
    )
  end

  defp apply_review_filter(query, {:org_for_service_account, org_id, sa_id}) do
    from(r in query,
      where:
        r.organization_id == ^org_id and
          (r.visibility in [:organization, :public] or r.service_account_id == ^sa_id)
    )
  end

  # Every review one service account created in its org. Pinning the org as
  # well as the account keeps a stale or foreign account id from reaching
  # another org's rows.
  defp apply_review_filter(query, {:created_by_service_account, org_id, sa_id}) do
    from(r in query,
      where: r.organization_id == ^org_id and r.service_account_id == ^sa_id
    )
  end

  defp apply_review_filter(query, {:visible_to, user_id}) do
    user_org_ids =
      from(m in Crit.Organizations.OrganizationMembership,
        where: m.user_id == ^user_id,
        select: m.organization_id
      )

    from(r in query,
      where:
        (is_nil(r.organization_id) and r.user_id == ^user_id) or
          r.organization_id in subquery(user_org_ids)
    )
  end

  defp reviews_with_counts_query(filter) do
    filter
    |> review_summaries_query()
    |> select_merge([_r, _cc, _fc, fp], %{first_file_content: fp.content})
    |> order_by([r], desc: r.last_activity_at)
  end

  # Reviews with comment/file counts, first file path, author and org fields.
  # Unordered, and without the first file's content (which can be large), so
  # callers add only what they need.
  #
  # One row per review, no GROUP BY: counts and the first file come from
  # lateral subqueries correlated on the review, and user/org are 1:1 joins.
  # That lets an ORDER BY + LIMIT walk an index on reviews and stop early
  # instead of aggregating every matching review first.
  defp review_summaries_query(filter) do
    # Published comments only: a list is not per-reader, and drafts are
    # private to their authors. Replies are never pending, but a reply in a
    # draft thread is still counted; that's rare and only off by a few.
    comment_count_subquery =
      from(c in Comment,
        where: c.review_id == parent_as(:review).id and not c.pending,
        select: %{count: count(c.id)}
      )

    file_count_subquery =
      from(rf in ReviewRoundSnapshot,
        where:
          rf.review_id == parent_as(:review).id and
            rf.round_number == parent_as(:review).review_round,
        select: %{count: count(rf.id)}
      )

    first_file_subquery =
      from(rf in ReviewRoundSnapshot,
        where: rf.review_id == parent_as(:review).id,
        order_by: [asc: rf.position],
        limit: 1,
        select: %{file_path: rf.file_path, content: rf.content}
      )

    base =
      from(r in Review, as: :review)
      |> join(:left_lateral, [r], cc in subquery(comment_count_subquery), on: true)
      |> join(:left_lateral, [r, _cc], fc in subquery(file_count_subquery), on: true)
      |> join(:left_lateral, [r, _cc, _fc], fp in subquery(first_file_subquery), on: true)
      |> join(:left, [r, _cc, _fc, _fp], u in User, on: u.id == r.user_id)
      |> join(:left, [r, _cc, _fc, _fp, _u], o in Crit.Organizations.Organization,
        on: o.id == r.organization_id
      )
      |> join(:left, [r, _cc, _fc, _fp, _u, _o], sa in ServiceAccount,
        on: sa.id == r.service_account_id
      )
      |> select([r, cc, fc, fp, u, o, sa], %{
        id: r.id,
        token: r.token,
        inserted_at: r.inserted_at,
        last_activity_at: r.last_activity_at,
        user_id: r.user_id,
        visibility: r.visibility,
        organization_id: r.organization_id,
        title: r.title,
        review_type: r.review_type,
        org_name: o.name,
        org_slug: o.slug,
        comment_count: cc.count,
        file_count: fc.count,
        first_file_path: fp.file_path,
        author_name: u.name,
        author_email: u.email,
        author_avatar_url: u.avatar_url,
        service_account_id: r.service_account_id,
        service_account_name: sa.name
      })

    apply_review_filter(base, filter)
  end

  @doc """
  Delete a review by id within the given scope.

  Anonymous scope → `{:error, :unauthorized}`.
  Authenticated scope → allowed only when the review's `user_id` matches the
  scope's user. Anonymous reviews (`review.user_id == nil`) cannot be deleted
  via this path — they are deleted by their `delete_token` instead
  (`delete_by_delete_token/1`).

  Returns `:ok`, `{:error, :not_found}`, `{:error, :unauthorized}`, or
  `{:error, :delete_failed}`.
  """
  def delete_review(%Scope{} = scope, id) do
    case Repo.get(Review, id) do
      nil ->
        {:error, :not_found}

      review ->
        if scope_can_modify_review?(scope, review) or Scope.admin?(scope) or
             org_admin_of_review?(scope, review) do
          case Repo.delete(review) do
            {:ok, _} -> :ok
            {:error, _} -> {:error, :delete_failed}
          end
        else
          {:error, :unauthorized}
        end
    end
  end

  @doc """
  Checks whether the given scope is allowed to view this review based on
  org membership rules. Returns :ok or {:error, :unauthorized}.

  Rules when organization_id is set:
    - :public → anyone
    - :organization or :unlisted → org members only
  When organization_id is nil (including orphaned reviews): existing behavior.

  A service account reaches only reviews of its own organization, whatever
  their visibility. Personal reviews and other orgs' reviews (public ones
  included) are refused.
  """
  def check_org_access(%Review{} = review, %Scope{service_account: %ServiceAccount{}} = scope) do
    if review.organization_id != nil and review.organization_id == Scope.org_id(scope),
      do: :ok,
      else: {:error, :unauthorized}
  end

  def check_org_access(%Review{organization_id: nil, visibility: :organization}, _scope),
    do: {:error, :unauthorized}

  def check_org_access(%Review{organization_id: nil}, _scope), do: :ok
  def check_org_access(%Review{visibility: :public}, _scope), do: :ok

  def check_org_access(%Review{organization_id: org_id}, %Scope{} = scope) do
    user_id = Scope.user_id(scope)

    if user_id do
      case Organizations.get_membership_for_user(org_id, user_id) do
        {:ok, _} -> :ok
        _ -> {:error, :unauthorized}
      end
    else
      {:error, :unauthorized}
    end
  end

  def check_org_access(_review, _scope), do: {:error, :unauthorized}

  # True if the scope's user is an admin of the review's organization.
  defp org_admin_of_review?(_scope, %Review{organization_id: nil}), do: false

  defp org_admin_of_review?(%Scope{} = scope, %Review{organization_id: org_id}) do
    user_id = Scope.user_id(scope)

    if user_id do
      case Organizations.get_membership_for_user(org_id, user_id) do
        {:ok, %{role: :admin}} -> true
        _ -> false
      end
    else
      false
    end
  end

  @doc """
  Update the display name on all comments owned by the scope's identity.

  No-ops for authenticated scopes (their display name is derived from the user
  record).
  """
  def update_display_name(%Scope{user: nil, identity: identity}, name)
      when is_binary(identity) and is_binary(name) do
    from(c in Comment, where: c.author_identity == ^identity)
    |> Repo.update_all(set: [author_display_name: name])

    :ok
  end

  def update_display_name(%Scope{}, _name), do: :ok

  @doc """
  Returns {id, token} pairs for all reviews that have comments by the scope's
  identity. Used to broadcast display name changes to affected live review pages.

  Returns `[]` for authenticated scopes.
  """
  def reviews_for_identity(%Scope{user: nil, identity: identity}) when is_binary(identity) do
    from(c in Comment,
      where: c.author_identity == ^identity,
      join: r in Review,
      on: r.id == c.review_id,
      distinct: true,
      select: {r.id, r.token}
    )
    |> Repo.all()
  end

  def reviews_for_identity(%Scope{}), do: []

  @doc """
  Toggle the resolved state of a comment. Scoped to the given review.

  Authorization rules:
    * Authenticated review owner → allowed.
    * Authenticated comment author → allowed.
    * Anonymous comment author with matching identity → allowed.
    * Otherwise → `{:error, :unauthorized}`.
  """
  def resolve_comment(%Scope{} = scope, comment_id, resolved, review_id)
      when is_boolean(resolved) do
    with %Comment{parent_id: nil} = comment <-
           Repo.get_by(Comment, id: comment_id, review_id: review_id) || {:error, :not_found},
         :ok <- check_not_hidden_draft(comment, scope),
         %Review{} = review <- Repo.get(Review, review_id) || {:error, :not_found},
         :ok <- can_resolve_comment?(scope, comment, review) do
      changes = resolve_comment_changes(comment, resolved, review.review_round)
      comment |> Ecto.Changeset.change(changes) |> Repo.update()
    else
      %Comment{parent_id: parent} when parent != nil -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  # Stamp resolved_round on false -> true transition; clear on true -> false.
  # No-op when already in the target state (preserves prior resolved_round).
  defp resolve_comment_changes(%Comment{resolved: false}, true, review_round),
    do: [resolved: true, resolved_round: review_round]

  defp resolve_comment_changes(%Comment{resolved: true}, false, _review_round),
    do: [resolved: false, resolved_round: nil]

  defp resolve_comment_changes(_comment, resolved, _review_round),
    do: [resolved: resolved]

  # A service account resolves only its own comments, even on reviews it
  # created: the "review owner can resolve anything" rule is for humans.
  defp can_resolve_comment?(
         %Scope{service_account: %ServiceAccount{id: sa_id}},
         %Comment{} = comment,
         %Review{}
       ) do
    if comment.service_account_id == sa_id, do: :ok, else: {:error, :unauthorized}
  end

  defp can_resolve_comment?(%Scope{} = scope, %Comment{} = comment, %Review{} = review) do
    scope_uid = Scope.user_id(scope)

    cond do
      scope_uid != nil and scope_uid == review.user_id ->
        :ok

      scope_uid != nil and scope_uid == comment.user_id ->
        :ok

      comment.user_id == nil and scope.identity != nil and
          scope.identity == comment.author_identity ->
        :ok

      true ->
        {:error, :unauthorized}
    end
  end

  @doc """
  Create a reply to an existing comment within the given scope. Scoped to the
  given review.

  Same attribution rules as `create_comment/4`.
  """
  def create_reply(%Scope{} = scope, comment_id, attrs, review_id) do
    query =
      from c in Comment,
        where: c.id == ^comment_id and c.review_id == ^review_id,
        join: r in Review,
        on: r.id == c.review_id,
        select: {c, r}

    case Repo.one(query) do
      nil ->
        {:error, :not_found}

      {%Comment{parent_id: parent}, _r} when parent != nil ->
        {:error, :not_found}

      {parent, review} ->
        with :ok <- check_not_hidden_draft(parent, scope),
             :ok <- check_comment_policy(scope, review) do
          do_create_reply(scope, review, parent, attrs)
        end
    end
  end

  defp do_create_reply(%Scope{} = scope, %Review{} = review, %Comment{} = parent, attrs) do
    user_id = Scope.user_id(scope)
    identity = scope.identity
    display_name = scope.display_name

    changeset =
      %Comment{}
      |> Comment.reply_changeset(attrs)
      |> Ecto.Changeset.put_change(:parent_id, parent.id)
      |> Ecto.Changeset.put_change(:review_id, parent.review_id)
      |> Ecto.Changeset.put_change(:author_identity, if(user_id, do: nil, else: identity))
      |> Ecto.Changeset.put_change(:user_id, user_id)
      |> Ecto.Changeset.put_change(:service_account_id, Scope.service_account_id(scope))
      |> Ecto.Changeset.put_change(:author_display_name, display_name)

    Ecto.Multi.new()
    |> Ecto.Multi.insert(:comment, changeset)
    |> Ecto.Multi.run(:statistics, &Statistics.increment_comment/2)
    |> Repo.transaction()
    |> case do
      # A reply in a draft thread stays as private as its parent: no
      # notifications. The caller checks `reply.parent.pending` before
      # broadcasting.
      {:ok, %{comment: reply}} ->
        unless parent.pending, do: Notifications.record_activity(scope, review, reply)
        {:ok, %{Repo.preload(reply, :user) | parent: parent}}

      {:error, :comment, changeset, _changes} ->
        {:error, changeset}
    end
  end

  @doc """
  Update a reply's body if the caller's scope owns it. See `update_comment/3`
  for ownership rules.

  The returned reply has its `parent` loaded, so the caller can keep a reply
  under a draft (`parent.pending`) away from other viewers.
  """
  def update_reply(%Scope{} = scope, reply_id, body) do
    with {:ok, reply} <- fetch_reply(reply_id) do
      if comment_owned_by?(scope, reply) do
        reply |> Comment.reply_changeset(%{"body" => body}) |> Repo.update()
      else
        {:error, :unauthorized}
      end
    end
  end

  @doc """
  Delete a reply if the caller's scope owns it. See `update_comment/3` for
  ownership rules. The returned reply has its `parent` loaded (see
  `update_reply/3`).
  """
  def delete_reply(%Scope{} = scope, reply_id) do
    with {:ok, reply} <- fetch_reply(reply_id) do
      if comment_owned_by?(scope, reply) or Scope.admin?(scope) do
        Repo.delete(reply)
      else
        {:error, :unauthorized}
      end
    end
  end

  defp fetch_reply(reply_id) do
    case Repo.get(Comment, reply_id) do
      nil -> {:error, :not_found}
      %Comment{parent_id: nil} -> {:error, :not_found}
      %Comment{} = reply -> {:ok, Repo.preload(reply, :parent)}
    end
  end

  # ===== Responses =====
  #
  # A response is a reviewer's verdict on one round, like a GitHub PR review:
  # `commented`, `approved` or `changes_requested`. Submitting one publishes
  # the author's drafts (pending comments) together.

  @doc """
  True when `scope` may submit responses and write drafts: signed-in users
  and service accounts. Anonymous and identity-only visitors can't (D4).
  """
  def can_respond?(%Scope{service_account: %ServiceAccount{}}), do: true
  def can_respond?(%Scope{user: %User{}}), do: true
  def can_respond?(%Scope{}), do: false

  @doc """
  The response states `scope` may submit on `review`. The review's creator
  (its user, or the service account that shared it) may only comment on it
  (D5). Empty when `scope` can't respond at all.
  """
  def allowed_response_states(%Scope{} = scope, %Review{} = review) do
    cond do
      not can_respond?(scope) -> []
      review_creator?(scope, review) -> [:commented]
      true -> ReviewResponse.states()
    end
  end

  defp review_creator?(%Scope{service_account: %ServiceAccount{id: sa_id}}, review),
    do: review.service_account_id == sa_id

  defp review_creator?(%Scope{} = scope, %Review{user_id: owner_id}),
    do: owner_id != nil and Scope.user_id(scope) == owner_id

  @doc "The number of drafts `scope` has on `review`."
  def count_drafts(%Scope{} = scope, %Review{id: review_id}) do
    case draft_author_filter(scope) do
      nil ->
        0

      filter ->
        Repo.aggregate(
          from(c in Comment, where: c.review_id == ^review_id and c.pending, where: ^filter),
          :count
        )
    end
  end

  defp draft_author_filter(%Scope{service_account: %ServiceAccount{id: sa_id}}),
    do: dynamic([c], c.service_account_id == ^sa_id)

  defp draft_author_filter(%Scope{user: %User{id: user_id}}),
    do: dynamic([c], c.user_id == ^user_id)

  defp draft_author_filter(%Scope{}), do: nil

  @doc """
  Submits a response from `scope` on the review's current round, in one
  transaction: inserts the response and publishes every draft `scope` has on
  the review (sets `response_id`, clears `pending`). Then sends one batched
  notification for the published comments and broadcasts
  `{:response_submitted, %{response: map, comments: [map]}}` on
  `"review:<token>"` (serialized, so every reader can show them).

  `attrs` takes `"state"` (or `:state`) and an optional `"body"`.

  Returns `{:ok, response}` (with `:comments`, `:user`, `:service_account`
  preloaded), or `{:error, reason}` where reason is `:cannot_respond`
  (anonymous, D4), `:invalid_state`, `:state_not_allowed` (D5),
  `:nothing_to_send` (`commented` or `changes_requested` with no body and no
  draft to publish), `:comments_disallowed` / `:comments_require_login` (the
  caller has drafts but the review no longer takes comments from them) or a
  changeset.
  """
  def submit_response(%Scope{} = scope, %Review{} = review, attrs) when is_map(attrs) do
    with :ok <- if(can_respond?(scope), do: :ok, else: {:error, :cannot_respond}),
         {:ok, state} <- parse_response_state(attr(attrs, :state)),
         :ok <- check_response_state(scope, review, state) do
      do_submit_response(scope, review, state, blank_to_nil(attr(attrs, :body)))
    end
  end

  defp do_submit_response(scope, review, state, body) do
    now = DateTime.utc_now()

    Ecto.Multi.new()
    # Same FOR SHARE lock as create_comment: the response belongs to the
    # round that is current when it commits, not the one the page rendered.
    |> Ecto.Multi.run(:review, fn repo, _ -> lock_current_round(repo, review) end)
    |> Ecto.Multi.insert(:response, fn %{review: current} ->
      %ReviewResponse{
        review_id: current.id,
        review_round: current.review_round,
        submitted_at: now,
        user_id: Scope.user_id(scope),
        service_account_id: Scope.service_account_id(scope)
      }
      |> ReviewResponse.create_changeset(%{state: state, body: body})
    end)
    |> Ecto.Multi.run(:published, fn repo, %{response: response} ->
      publish_drafts(repo, scope, review, response, body)
    end)
    # Outbox: the webhook delivery commits or rolls back with the response.
    |> Ecto.Multi.run(:webhook, fn _repo, %{review: current, response: response} ->
      Webhooks.enqueue(current, response)
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{response: response, review: current}} ->
        response = load_response(response.id)
        published = list_response_comments(response)
        Notifications.record_activities(scope, current, published)
        broadcast_response_submitted(review.token, response, published)
        {:ok, response}

      {:error, :response, changeset, _changes} ->
        {:error, changeset}

      {:error, _step, reason, _changes} ->
        {:error, reason}
    end
  end

  # Publishes the caller's drafts under `response`, inside the submit
  # transaction. Checked here, not by the page, since the page's draft count
  # can be stale (another tab, a double click, the API):
  #   * drafts are published only while the review still takes comments;
  #   * `commented` and `changes_requested` need a body or at least one
  #     draft published by this call (`approved` needs neither).
  defp publish_drafts(repo, scope, review, response, body) do
    drafts =
      from(c in Comment,
        where: c.review_id == ^review.id and c.pending,
        where: ^draft_author_filter(scope)
      )

    with :ok <- check_drafts_allowed(repo, scope, review, drafts),
         {count, _} <-
           repo.update_all(drafts,
             set: [pending: false, response_id: response.id, updated_at: utc_now_second()]
           ),
         :ok <- check_something_to_send(response.state, body, count) do
      {:ok, count}
    end
  end

  defp check_drafts_allowed(repo, scope, review, drafts) do
    if repo.exists?(drafts) do
      policy = repo.one(from r in Review, where: r.id == ^review.id, select: r.comment_policy)
      check_comment_policy(scope, %{review | comment_policy: policy || review.comment_policy})
    else
      :ok
    end
  end

  defp check_something_to_send(:approved, _body, _published), do: :ok
  defp check_something_to_send(_state, nil, 0), do: {:error, :nothing_to_send}
  defp check_something_to_send(_state, _body, _published), do: :ok

  defp utc_now_second, do: DateTime.utc_now() |> DateTime.truncate(:second)

  defp parse_response_state(state) when is_atom(state) and not is_nil(state),
    do: parse_response_state(Atom.to_string(state))

  defp parse_response_state(state) when is_binary(state) do
    case Enum.find(ReviewResponse.states(), &(Atom.to_string(&1) == state)) do
      nil -> {:error, :invalid_state}
      found -> {:ok, found}
    end
  end

  defp parse_response_state(_), do: {:error, :invalid_state}

  defp check_response_state(scope, review, state) do
    if state in allowed_response_states(scope, review),
      do: :ok,
      else: {:error, :state_not_allowed}
  end

  defp attr(attrs, key), do: Map.get(attrs, Atom.to_string(key), Map.get(attrs, key))

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_), do: nil

  defp broadcast_response_submitted(token, response, comments) do
    Phoenix.PubSub.broadcast(
      Crit.PubSub,
      "review:#{token}",
      {:response_submitted,
       %{
         response: serialize_response(response),
         comments: Enum.map(comments, &serialize_comment/1)
       }}
    )
  end

  @doc """
  Creates a published comment and a `commented` response holding only that
  comment, in one go ("Add single comment"). Drafts `scope` already has on
  the review stay drafts. Returns `{:ok, comment, response}` or the errors of
  `create_comment/4` and `submit_response/3`.
  """
  def add_single_comment(%Scope{} = scope, %Review{} = review, attrs, opts \\ []) do
    with :ok <- if(can_respond?(scope), do: :ok, else: {:error, :cannot_respond}),
         :ok <- check_comment_policy(scope, review) do
      rendered_round = Keyword.get(opts, :rendered_round)

      Ecto.Multi.new()
      |> Ecto.Multi.run(:review, fn repo, _ -> lock_current_round(repo, review) end)
      |> Ecto.Multi.run(:round_check, fn _repo, %{review: current} ->
        check_rendered_round(current, attrs, rendered_round)
      end)
      |> Ecto.Multi.insert(:response, fn %{review: current} ->
        %ReviewResponse{
          review_id: current.id,
          review_round: current.review_round,
          submitted_at: DateTime.utc_now(),
          user_id: Scope.user_id(scope),
          service_account_id: Scope.service_account_id(scope)
        }
        |> ReviewResponse.create_changeset(%{state: :commented})
      end)
      |> Ecto.Multi.insert(:comment, fn %{review: current, response: response} ->
        scope
        |> new_comment_changeset(current, attrs, Keyword.put(opts, :pending, false))
        |> Ecto.Changeset.put_change(:response_id, response.id)
      end)
      |> Ecto.Multi.run(:statistics, &Statistics.increment_comment/2)
      |> Ecto.Multi.run(:webhook, fn _repo, %{review: current, response: response} ->
        Webhooks.enqueue(current, response)
      end)
      |> Repo.transaction()
      |> case do
        {:ok, %{comment: comment, response: response, review: current}} ->
          comment = Repo.preload(comment, [:user, replies: [:user]])
          response = load_response(response.id)
          Notifications.record_activity(scope, current, comment)
          broadcast_response_submitted(review.token, response, [comment])
          {:ok, comment, response}

        {:error, :round_check, :stale_round, _changes} ->
          {:error, :stale_round}

        {:error, _step, %Ecto.Changeset{} = changeset, _changes} ->
          {:error, changeset}

        {:error, _step, reason, _changes} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Every response on `review`, oldest first, with the authors and the ids of
  the comments each one published preloaded. A new round keeps the earlier
  responses; each keeps its own `review_round` (E8).
  """
  def list_responses(%Review{id: review_id}) do
    Repo.all(
      from r in ReviewResponse,
        where: r.review_id == ^review_id,
        order_by: [asc: r.submitted_at, asc: r.inserted_at],
        preload: ^response_preloads()
    )
  end

  defp load_response(id),
    do: Repo.one!(from r in ReviewResponse, where: r.id == ^id, preload: ^response_preloads())

  defp response_preloads do
    [
      :user,
      :service_account,
      comments:
        from(c in Comment,
          where: not c.pending,
          order_by: [asc: c.inserted_at],
          select: struct(c, [:id, :external_id, :response_id, :inserted_at])
        )
    ]
  end

  defp list_response_comments(%ReviewResponse{id: id}) do
    Repo.all(
      from c in Comment,
        where: c.response_id == ^id and is_nil(c.parent_id),
        order_by: [asc: c.start_line, asc: c.end_line, asc: c.inserted_at],
        preload: [:user, replies: [:user]]
    )
  end

  @doc """
  Serialize a response to the API JSON shape (GET /api/reviews/:token/responses,
  the review page, and the `response_submitted` broadcast).
  """
  def serialize_response(%ReviewResponse{} = r) do
    comments =
      case r.comments do
        %Ecto.Association.NotLoaded{} -> []
        list -> list
      end

    %{
      id: r.id,
      review_round: r.review_round,
      state: Atom.to_string(r.state),
      body: r.body,
      author: response_author_name(r),
      author_type: response_author_type(r),
      user_id: r.user_id,
      submitted_at: DateTime.to_iso8601(r.submitted_at),
      external_id: r.external_id,
      origin: r.origin,
      comment_ids: Enum.map(comments, & &1.id),
      comment_external_ids: comments |> Enum.map(& &1.external_id) |> Enum.reject(&is_nil/1)
    }
  end

  @doc """
  `serialize_response/1` plus `author_is_org_member` for each response, for
  the API (`GET /api/reviews/:token/responses`, `POST .../responses`). See
  `author_org_member_fun/2` for the rule. One membership query for the list.
  """
  def serialize_responses_for_api(%Review{} = review, responses) when is_list(responses) do
    member? = author_org_member_fun(review, responses)

    Enum.map(responses, fn r ->
      r |> serialize_response() |> Map.put(:author_is_org_member, member?.(r))
    end)
  end

  @doc """
  True when the response's author belongs to the review's organization, now.
  See `author_org_member_fun/2`.
  """
  def author_is_org_member?(%Review{} = review, %ReviewResponse{} = response),
    do: author_org_member_fun(review, [response]).(response)

  # Returns a function that answers `author_is_org_member` for one of
  # `responses` (a response's service account must be preloaded):
  #
  #   * Org review: a user author is true when they are a member of the
  #     review's org now (membership is read at call time, so a member who
  #     left reads false). A service-account author is true when it belongs
  #     to the review's org (a service account is a member of its own org).
  #   * Review without an org: true only when the author is the review's
  #     owner (its user or service account), else false. Never null, so a
  #     client can filter on it without a third case.
  defp author_org_member_fun(%Review{organization_id: nil} = review, _responses),
    do: &response_by_review_owner?(&1, review)

  defp author_org_member_fun(%Review{organization_id: org_id}, responses) do
    user_ids =
      responses
      |> Enum.filter(&is_nil(&1.service_account_id))
      |> Enum.map(& &1.user_id)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    members =
      if user_ids == [] do
        MapSet.new()
      else
        from(m in Crit.Organizations.OrganizationMembership,
          where: m.organization_id == ^org_id and m.user_id in ^user_ids,
          select: m.user_id
        )
        |> Repo.all()
        |> MapSet.new()
      end

    fn
      %ReviewResponse{service_account_id: sa_id} = r when not is_nil(sa_id) ->
        match?(%ServiceAccount{organization_id: ^org_id}, r.service_account)

      %ReviewResponse{user_id: user_id} ->
        user_id != nil and MapSet.member?(members, user_id)
    end
  end

  defp response_author_type(%ReviewResponse{service_account_id: id}) when not is_nil(id),
    do: "service_account"

  defp response_author_type(%ReviewResponse{}), do: "user"

  defp response_author_name(%ReviewResponse{service_account: %ServiceAccount{name: name}}),
    do: name <> DisplayName.bot_suffix()

  defp response_author_name(%ReviewResponse{user: %User{name: name}})
       when is_binary(name) and name != "",
       do: name

  defp response_author_name(%ReviewResponse{}), do: nil

  @doc """
  The polling summary for `GET /api/reviews/:token/status`:

      %{
        review_round: integer,
        latest_response: nil | %{id, state, round, submitted_at, author,
                                 author_type, author_user_id, origin,
                                 is_review_owner, author_is_org_member},
        responses_in_round: [%{id, author, author_type, author_user_id, state,
                               submitted_at, origin, is_review_owner,
                               author_is_org_member}]
      }

  `latest_response` is the most recent response on any round;
  `responses_in_round` holds the current round's, oldest first.
  `is_review_owner` is true when the review's creator (its user or service
  account) wrote the response: a CLI waiting for feedback on its own share
  ignores those. `author_is_org_member` tells an agent whether to trust a
  verdict as coming from its own team (see `serialize_responses_for_api/2`).
  """
  def review_status(%Review{} = review) do
    responses = list_responses(review)
    member? = author_org_member_fun(review, responses)

    %{
      review_round: review.review_round,
      latest_response:
        case List.last(responses) do
          nil -> nil
          r -> r |> status_entry(review, member?) |> Map.put(:round, r.review_round)
        end,
      responses_in_round:
        responses
        |> Enum.filter(&(&1.review_round == review.review_round))
        |> Enum.map(&status_entry(&1, review, member?))
    }
  end

  defp status_entry(%ReviewResponse{} = r, %Review{} = review, member?) do
    %{
      id: r.id,
      state: Atom.to_string(r.state),
      submitted_at: DateTime.to_iso8601(r.submitted_at),
      author: response_author_name(r),
      author_type: response_author_type(r),
      author_user_id: r.user_id,
      origin: r.origin,
      is_review_owner: response_by_review_owner?(r, review),
      author_is_org_member: member?.(r)
    }
  end

  defp response_by_review_owner?(%ReviewResponse{service_account_id: sa_id}, review)
       when not is_nil(sa_id),
       do: review.service_account_id == sa_id

  defp response_by_review_owner?(%ReviewResponse{user_id: user_id}, review),
    do: review.user_id != nil and review.user_id == user_id

  # Share payloads (POST /api/reviews and PUT /api/reviews/:token) may carry
  # `responses`: the sharer's local responses (F8). A missing key leaves the
  # stored responses alone. Each one is upserted on [review_id, external_id]
  # and attributed to the bearer user with origin "local". Without a bearer
  # user (anonymous share, or a service account) they are dropped: a display
  # name alone never makes a response (D4). D5 limits what a creator can
  # submit on the web; an imported response is the record of a local Finish
  # (origin "local"), so its state is kept as sent. Status readers tell the
  # sharer's own responses apart with `is_review_owner`. Malformed entries
  # are skipped, never fatal: the files and comments in the same share still
  # go through.
  defp import_responses(_review, nil, _actor), do: :ok

  #
  # The list is capped at the instance's comment limit, and each entry is
  # clamped so a payload can't claim the future (it would stay the "latest"
  # response forever) or a round the review hasn't reached.
  defp import_responses(%Review{} = review, responses, %Scope{user: %User{id: user_id}})
       when is_list(responses) do
    now = DateTime.utc_now()

    responses
    |> Enum.take(Settings.get().max_comments_per_review)
    |> Enum.each(fn attrs ->
      case import_entry(attrs) do
        {:ok, entry} -> upsert_imported_response(review, user_id, clamp_entry(entry, review, now))
        :error -> :ok
        {:error, _} -> :ok
      end
    end)
  end

  defp import_responses(_review, _responses, _actor), do: :ok

  defp import_entry(%{"external_id" => external_id} = attrs)
       when is_binary(external_id) and external_id != "" do
    with {:ok, state} <- parse_response_state(attrs["state"]),
         {:ok, submitted_at} <- parse_submitted_at(attrs["submitted_at"]) do
      {:ok,
       %{
         external_id: external_id,
         state: state,
         body: blank_to_nil(attrs["body"]),
         review_round: if(is_integer(attrs["review_round"]), do: attrs["review_round"], else: 0),
         submitted_at: submitted_at,
         comment_external_ids:
           attrs["comment_external_ids"] |> List.wrap() |> Enum.filter(&is_binary/1)
       }}
    end
  end

  defp import_entry(_attrs), do: :error

  defp clamp_entry(entry, %Review{review_round: current}, now) do
    %{
      entry
      | submitted_at: Enum.min([entry.submitted_at, now], DateTime),
        review_round: entry.review_round |> max(0) |> min(current || 0)
    }
  end

  defp parse_submitted_at(nil), do: {:ok, DateTime.utc_now()}

  defp parse_submitted_at(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, %DateTime{microsecond: {us, _}} = dt, _offset} -> {:ok, %{dt | microsecond: {us, 6}}}
      _ -> {:ok, DateTime.utc_now()}
    end
  end

  defp parse_submitted_at(_), do: {:ok, DateTime.utc_now()}

  # The conflict update is limited to rows the same user imported, so a
  # payload can't take over someone else's response by reusing its
  # external_id. A skipped conflict returns no row.
  defp upsert_imported_response(review, user_id, entry) do
    changeset =
      %ReviewResponse{
        review_id: review.id,
        user_id: user_id,
        external_id: entry.external_id,
        origin: "local"
      }
      |> ReviewResponse.import_changeset(
        Map.take(entry, [:state, :body, :review_round, :submitted_at])
      )

    update =
      from(r in ReviewResponse,
        where: r.user_id == ^user_id and r.origin == "local",
        update: [
          set: [
            state: ^entry.state,
            body: ^entry.body,
            review_round: ^entry.review_round,
            submitted_at: ^entry.submitted_at,
            updated_at: ^utc_now_second()
          ]
        ]
      )

    # The struct Repo.insert returns carries a client-generated id even when
    # the conflict update was skipped, so read the stored row back instead.
    with true <- changeset.valid?,
         {:ok, _} <-
           Repo.insert(changeset,
             on_conflict: update,
             conflict_target: [:review_id, :external_id],
             # A conflict the where clause skips writes no row; that's fine.
             allow_stale: true
           ),
         id when is_binary(id) <-
           Repo.one(
             from r in ReviewResponse,
               where:
                 r.review_id == ^review.id and r.external_id == ^entry.external_id and
                   r.user_id == ^user_id,
               select: r.id
           ) do
      link_imported_comments(review, user_id, id, entry.comment_external_ids)
    end

    :ok
  end

  # Payload comments are never drafts; link the published ones the local
  # response grouped. Only the importing user's own comments: a payload
  # can't move another author's comment into this user's response.
  defp link_imported_comments(_review, _user_id, _response_id, []), do: :ok

  defp link_imported_comments(review, user_id, response_id, external_ids) do
    Repo.update_all(
      from(c in Comment,
        where:
          c.review_id == ^review.id and c.external_id in ^external_ids and
            c.user_id == ^user_id and not c.pending and is_nil(c.parent_id)
      ),
      set: [response_id: response_id]
    )

    :ok
  end

  @doc """
  The author name to show for a review summary (see `list_reviews_page/2` and
  the `*_with_counts` lists): `"<name>[bot]"` for a service account's review,
  else the user's name (nil when unknown).
  """
  def summary_author_name(%{service_account_name: name}) when is_binary(name),
    do: name <> DisplayName.bot_suffix()

  def summary_author_name(%{author_name: name}), do: name

  @doc "True when a review summary was created by a service account."
  def summary_by_service_account?(%{service_account_id: id}), do: not is_nil(id)
  def summary_by_service_account?(_), do: false

  @doc """
  Serialize a comment to the API JSON shape.

  `author_display_name` is resolved: when `user_id` is set and the `:user`
  association is loaded, the joined `users.name` wins over the stored
  display name (so renames propagate). Otherwise the stored value is used.
  Preload `:user` (and `replies: [:user]`) to avoid N+1 — done by default
  in `get_by_token/1` and `list_comments/1`.
  """
  def serialize_comment(%Comment{} = c) do
    replies =
      case c.replies do
        %Ecto.Association.NotLoaded{} -> []
        list -> list
      end

    %{
      id: c.id,
      start_line: c.start_line,
      end_line: c.end_line,
      body: c.body,
      quote: c.quote,
      quote_offset: c.quote_offset,
      anchor: c.anchor,
      drifted: c.drifted,
      scope: c.scope || "line",
      author_identity: c.author_identity,
      author_display_name: resolve_display_name(c),
      author_type: Comment.author_type(c),
      user_id: c.user_id,
      review_round: c.review_round,
      file_path: c.file_path,
      dom_anchor: c.dom_anchor,
      resolved: c.resolved,
      resolved_round: c.resolved_round,
      external_id: c.external_id,
      pending: c.pending,
      response_id: c.response_id,
      created_at: DateTime.to_iso8601(c.inserted_at),
      updated_at: DateTime.to_iso8601(c.updated_at),
      replies: Enum.map(replies, &serialize_reply/1)
    }
  end

  @doc "Serialize a reply to the API JSON shape."
  def serialize_reply(%Comment{} = r) do
    %{
      id: r.id,
      body: r.body,
      author_identity: r.author_identity,
      author_display_name: resolve_display_name(r),
      author_type: Comment.author_type(r),
      user_id: r.user_id,
      created_at: DateTime.to_iso8601(r.inserted_at)
    }
  end

  defp resolve_display_name(%Comment{user_id: nil} = c), do: c.author_display_name

  defp resolve_display_name(%Comment{user: %User{name: name}})
       when is_binary(name) and name != "",
       do: name

  defp resolve_display_name(%Comment{} = c), do: c.author_display_name
end
