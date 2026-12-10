defmodule Crit.ServiceAccounts do
  @moduledoc """
  Org-owned service accounts and their `crit_sa_` bearer tokens.

  Management functions take an org-admin scope (`Scope.put_organization/3`
  with an admin membership) and only touch that org's rows. `verify_token/1`
  is the token-authed entry point used by the API auth plugs.
  """

  import Ecto.Query

  alias Crit.Accounts.Scope
  alias Crit.{Organizations, Repo}
  alias Crit.{ServiceAccount, ServiceAccountToken, Webhooks}

  @token_prefix "crit_sa_"
  @default_expiry_days 90
  @expiring_soon_days 14
  # `last_used_at` is written at most this often per token, so a polling
  # agent does not turn every request into a write.
  @last_used_interval_seconds 300

  def token_prefix, do: @token_prefix
  def default_expiry_days, do: @default_expiry_days
  def expiring_soon_days, do: @expiring_soon_days

  @doc """
  A token's state at `now`, for display: `:revoked`, `:expired`,
  `:expiring_soon` (active, expires within #{@expiring_soon_days} days) or
  `:active`.
  """
  def token_status(%ServiceAccountToken{revoked_at: %DateTime{}}, _now), do: :revoked
  def token_status(%ServiceAccountToken{expires_at: nil}, _now), do: :active

  def token_status(%ServiceAccountToken{expires_at: %DateTime{} = expires_at}, now) do
    cond do
      DateTime.compare(expires_at, now) != :gt ->
        :expired

      DateTime.compare(expires_at, DateTime.add(now, @expiring_soon_days, :day)) != :gt ->
        :expiring_soon

      true ->
        :active
    end
  end

  ## Service accounts

  @doc """
  Creates a service account in the scope's organization. Org admins only.
  Returns `{:ok, service_account}`, `{:error, :unauthorized}` or
  `{:error, changeset}`.
  """
  def create(%Scope{} = scope, attrs) when is_map(attrs) do
    with :ok <- check_org_admin(scope) do
      %ServiceAccount{
        organization_id: Scope.org_id(scope),
        created_by_user_id: Scope.user_id(scope)
      }
      |> ServiceAccount.changeset(attrs)
      |> Repo.insert()
    end
  end

  @doc "Lists the scope's organization's service accounts, by name. Org admins only."
  def list_for_org(%Scope{} = scope) do
    with :ok <- check_org_admin(scope) do
      org_id = Scope.org_id(scope)

      accounts =
        from(sa in ServiceAccount,
          where: sa.organization_id == ^org_id,
          order_by: [asc: fragment("lower(?)", sa.name)],
          preload: [tokens: ^from(t in ServiceAccountToken, order_by: [desc: t.inserted_at])]
        )
        |> Repo.all()

      {:ok, accounts}
    end
  end

  @doc "Fetches one service account of the scope's organization. Org admins only."
  def get(%Scope{} = scope, id) do
    with :ok <- check_org_admin(scope),
         {:ok, uuid} <- cast_id(id),
         %ServiceAccount{} = sa <- Repo.get(ServiceAccount, uuid),
         :ok <- check_belongs_to_org(scope, sa) do
      {:ok, sa}
    else
      nil -> {:error, :not_found}
      :error -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  @doc """
  Deletes a service account, its tokens and its delivery log. Its reviews and
  published comments stay, with `service_account_id` cleared. Its drafts are
  deleted with it: without an author nobody could see, submit or remove
  them. Org admins only.
  """
  def delete(%Scope{} = scope, %ServiceAccount{} = service_account) do
    with :ok <- check_org_admin(scope),
         :ok <- check_belongs_to_org(scope, service_account) do
      Repo.transact(fn ->
        Repo.delete_all(
          from c in Crit.Comment,
            where: c.service_account_id == ^service_account.id and c.pending
        )

        Repo.delete(service_account)
      end)
    end
  end

  @doc """
  Sets or clears the webhook URL. Org admins only.

  Saving a URL also re-enables a webhook that was disabled after failures. The
  first time a URL is set, a signing secret is generated. A blank URL clears
  the URL and the secret.

  Returns `{:ok, service_account, secret}`, where `secret` is the new
  plaintext secret (shown once) or nil when no secret was generated, or
  `{:error, :unauthorized}` / `{:error, changeset}`.
  """
  def update_webhook(%Scope{} = scope, %ServiceAccount{} = service_account, attrs)
      when is_map(attrs) do
    with :ok <- check_org_admin(scope),
         :ok <- check_belongs_to_org(scope, service_account) do
      Repo.transact(fn -> lock_and_update_webhook(service_account, attrs) end)
      |> case do
        {:ok, {updated, secret}} -> {:ok, updated, secret}
        {:error, _} = error -> error
      end
    end
  end

  # Builds the change from the row as it is now, locked: the page's copy can
  # be stale (a background disable, another admin's save), and a change to a
  # value the stale copy already holds would be dropped.
  defp lock_and_update_webhook(%ServiceAccount{id: id}, attrs) do
    case lock_service_account(id) do
      nil -> {:error, :not_found}
      service_account -> do_update_webhook(service_account, attrs)
    end
  end

  defp do_update_webhook(service_account, attrs) do
    changeset = ServiceAccount.webhook_changeset(service_account, attrs)

    {changeset, secret} =
      case Ecto.Changeset.get_field(changeset, :webhook_url) do
        nil ->
          {Ecto.Changeset.change(changeset,
             webhook_secret_encrypted: nil,
             webhook_disabled_at: nil
           ), nil}

        _url when is_nil(service_account.webhook_secret_encrypted) ->
          secret = Webhooks.generate_secret()

          {Ecto.Changeset.change(changeset,
             webhook_secret_encrypted: Webhooks.encrypt_secret(secret),
             webhook_disabled_at: nil
           ), secret}

        _url ->
          {Ecto.Changeset.change(changeset, webhook_disabled_at: nil), nil}
      end

    # Saving starts the auto-disable clock afresh (Crit.Webhooks).
    changeset = Ecto.Changeset.change(changeset, webhook_failing_since: nil)

    case Repo.update(changeset) do
      {:ok, updated} -> {:ok, {updated, secret}}
      {:error, changeset} -> {:error, changeset}
    end
  end

  defp lock_service_account(id) do
    from(sa in ServiceAccount, where: sa.id == ^id, lock: "FOR UPDATE")
    |> Repo.one()
  end

  @doc """
  Replaces the webhook signing secret. The old one stops working at once.
  Org admins only. Returns `{:ok, service_account, secret}` with the new
  plaintext, or `{:error, :no_webhook}` when no URL is set.
  """
  def rotate_webhook_secret(%Scope{} = scope, %ServiceAccount{} = service_account) do
    with :ok <- check_org_admin(scope),
         :ok <- check_belongs_to_org(scope, service_account) do
      Repo.transact(fn -> lock_and_rotate_secret(service_account) end)
      |> case do
        {:ok, {updated, secret}} -> {:ok, updated, secret}
        {:error, _} = error -> error
      end
    end
  end

  defp lock_and_rotate_secret(%ServiceAccount{id: id}) do
    with %ServiceAccount{} = service_account <- lock_service_account(id) || {:error, :not_found},
         :ok <- check_has_webhook(service_account) do
      secret = Webhooks.generate_secret()

      service_account
      |> Ecto.Changeset.change(webhook_secret_encrypted: Webhooks.encrypt_secret(secret))
      |> Repo.update()
      |> case do
        {:ok, updated} -> {:ok, {updated, secret}}
        {:error, changeset} -> {:error, changeset}
      end
    end
  end

  @doc """
  Reviews created by `service_account`, most recently active first, as
  summaries with counts (`Crit.Reviews.list_service_account_reviews_paginated/3`).
  Only reviews in the scope's organization. Org admins only.

  Options: `:page` (default 1), `:per_page` (default 15).
  Returns `{:ok, {reviews, total_count}}` or `{:error, :unauthorized}`.
  """
  def list_reviews(%Scope{} = scope, %ServiceAccount{} = service_account, opts \\ []) do
    with :ok <- check_org_admin(scope),
         :ok <- check_belongs_to_org(scope, service_account) do
      {:ok,
       Crit.Reviews.list_service_account_reviews_paginated(
         Scope.org_id(scope),
         service_account.id,
         opts
       )}
    end
  end

  defp check_token_of(_token, nil), do: :ok

  defp check_token_of(%ServiceAccountToken{service_account_id: id}, %ServiceAccount{id: id}),
    do: :ok

  defp check_token_of(_token, _service_account), do: {:error, :not_found}

  defp check_has_webhook(%ServiceAccount{webhook_url: url}) when is_binary(url), do: :ok
  defp check_has_webhook(_), do: {:error, :no_webhook}

  ## Tokens

  @doc """
  Issues a token for `service_account`. Org admins of its org only.

  `attrs`: `name`, `scopes` (a non-empty subset of
  `ServiceAccountToken.valid_scopes/0`) and `expires_at`:

    * missing or nil: expires in #{@default_expiry_days} days
    * `:never` or `"never"`: never expires
    * a `DateTime` in the future: expires then

  Returns `{:ok, {plaintext, token}}`. The plaintext is shown once and never
  stored.
  """
  def create_token(%Scope{} = scope, %ServiceAccount{} = service_account, attrs)
      when is_map(attrs) do
    with :ok <- check_org_admin(scope),
         :ok <- check_belongs_to_org(scope, service_account),
         {:ok, expires_at} <- resolve_expiry(fetch_attr(attrs, :expires_at)) do
      plaintext =
        @token_prefix <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

      %ServiceAccountToken{
        service_account_id: service_account.id,
        token_hash: hash_token(plaintext),
        expires_at: expires_at
      }
      |> ServiceAccountToken.create_changeset(%{
        name: fetch_attr(attrs, :name),
        scopes: fetch_attr(attrs, :scopes)
      })
      |> Repo.insert()
      |> case do
        {:ok, token} -> {:ok, {plaintext, token}}
        {:error, changeset} -> {:error, changeset}
      end
    end
  end

  @doc """
  Every token of `service_account`, revoked and expired ones included, newest
  first. Org admins of its org only.
  """
  def list_tokens(%Scope{} = scope, %ServiceAccount{} = service_account) do
    with :ok <- check_org_admin(scope),
         :ok <- check_belongs_to_org(scope, service_account) do
      tokens =
        from(t in ServiceAccountToken,
          where: t.service_account_id == ^service_account.id,
          order_by: [desc: t.inserted_at, desc: t.id]
        )
        |> Repo.all()

      {:ok, tokens}
    end
  end

  @doc """
  Revokes a token by id. Org admins of the token's org only. Idempotent: an
  already revoked token keeps its first `revoked_at`.
  """
  def revoke_token(%Scope{} = scope, token_id), do: do_revoke_token(scope, nil, token_id)

  @doc """
  Like `revoke_token/2`, but only for a token of `service_account`: a token
  of any other account is `{:error, :not_found}`.
  """
  def revoke_token(%Scope{} = scope, %ServiceAccount{} = service_account, token_id),
    do: do_revoke_token(scope, service_account, token_id)

  defp do_revoke_token(scope, service_account, token_id) do
    with :ok <- check_org_admin(scope),
         {:ok, uuid} <- cast_id(token_id),
         %ServiceAccountToken{} = token <-
           Repo.get(ServiceAccountToken, uuid) |> Repo.preload(:service_account),
         :ok <- check_token_of(token, service_account),
         :ok <- check_belongs_to_org(scope, token.service_account) do
      case token.revoked_at do
        nil ->
          token
          |> Ecto.Changeset.change(revoked_at: now())
          |> Repo.update()

        _revoked ->
          {:ok, token}
      end
    else
      nil -> {:error, :not_found}
      :error -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  @doc """
  Active tokens of the scope's organization that expire within
  #{@expiring_soon_days} days. Org admins only.
  """
  def expiring_soon(%Scope{} = scope) do
    with :ok <- check_org_admin(scope) do
      org_id = Scope.org_id(scope)
      now = now()
      horizon = DateTime.add(now, @expiring_soon_days, :day)

      tokens =
        from(t in ServiceAccountToken,
          join: sa in assoc(t, :service_account),
          where: sa.organization_id == ^org_id,
          where: is_nil(t.revoked_at),
          where: not is_nil(t.expires_at) and t.expires_at > ^now and t.expires_at <= ^horizon,
          order_by: [asc: t.expires_at],
          preload: [service_account: sa]
        )
        |> Repo.all()

      {:ok, tokens}
    end
  end

  @doc """
  Verifies a `crit_sa_` plaintext token. On success returns
  `{:ok, %{service_account: sa, token: token}}` with the service account's
  organization preloaded, and records `last_used_at` (at most every
  #{@last_used_interval_seconds} seconds).

  Errors: `{:error, :invalid}` (unknown or not a service token),
  `{:error, :revoked}`, `{:error, :expired}`.
  """
  def verify_token(@token_prefix <> _ = plaintext) do
    query =
      from(t in ServiceAccountToken,
        where: t.token_hash == ^hash_token(plaintext),
        preload: [service_account: :organization]
      )

    now = now()

    case Repo.one(query) do
      nil ->
        {:error, :invalid}

      %ServiceAccountToken{revoked_at: %DateTime{}} ->
        {:error, :revoked}

      %ServiceAccountToken{} = token ->
        if ServiceAccountToken.active?(token, now) do
          touch_last_used(token, now)
          {:ok, %{service_account: token.service_account, token: token}}
        else
          {:error, :expired}
        end
    end
  end

  def verify_token(_plaintext), do: {:error, :invalid}

  @doc "True if `plaintext` has the service-token prefix."
  def service_token?(@token_prefix <> _), do: true
  def service_token?(_), do: false

  # One conditional UPDATE: no read-modify-write race between requests, and no
  # write at all while the stored value is recent.
  defp touch_last_used(%ServiceAccountToken{id: id}, now) do
    stale_before = DateTime.add(now, -@last_used_interval_seconds, :second)

    from(t in ServiceAccountToken,
      where: t.id == ^id,
      where: is_nil(t.last_used_at) or t.last_used_at < ^stale_before
    )
    |> Repo.update_all(set: [last_used_at: now])

    :ok
  end

  defp hash_token(plaintext),
    do: Base.url_encode64(:crypto.hash(:sha256, plaintext), padding: false)

  defp resolve_expiry(nil), do: {:ok, DateTime.add(now(), @default_expiry_days, :day)}
  defp resolve_expiry(never) when never in [:never, "never"], do: {:ok, nil}

  defp resolve_expiry(%DateTime{} = expires_at) do
    expires_at = DateTime.truncate(expires_at, :second)

    if DateTime.compare(expires_at, now()) == :gt,
      do: {:ok, expires_at},
      else: {:error, :invalid_expiry}
  end

  defp resolve_expiry(_), do: {:error, :invalid_expiry}

  defp fetch_attr(attrs, key), do: Map.get(attrs, key, Map.get(attrs, Atom.to_string(key)))

  # Re-reads the membership: a page opened while the user was an admin must
  # not keep minting tokens after a demotion.
  defp check_org_admin(scope) do
    if Organizations.admin_now?(scope), do: :ok, else: {:error, :unauthorized}
  end

  defp check_belongs_to_org(scope, %ServiceAccount{organization_id: org_id}) do
    if org_id == Scope.org_id(scope), do: :ok, else: {:error, :unauthorized}
  end

  defp cast_id(id) when is_binary(id), do: Ecto.UUID.cast(id)
  defp cast_id(_), do: :error

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
