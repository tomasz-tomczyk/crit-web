defmodule Crit.ServiceAccountsFixtures do
  @moduledoc """
  Test helpers for service accounts and their tokens. They go through
  `Crit.ServiceAccounts`, acting as an admin of the organization.
  """

  import Ecto.Query

  alias Crit.Accounts.Scope
  alias Crit.Organizations.OrganizationMembership
  alias Crit.{Repo, ServiceAccounts, ServiceAccountToken}

  @doc "Every scope a service token can hold."
  def all_token_scopes, do: ServiceAccountToken.valid_scopes()

  @doc """
  An admin scope for `org` (its first admin), as the org settings UI would
  have.
  """
  def org_admin_scope(org) do
    membership =
      from(m in OrganizationMembership,
        where: m.organization_id == ^org.id and m.role == :admin,
        order_by: [asc: m.inserted_at],
        limit: 1,
        preload: :user
      )
      |> Repo.one!()

    membership.user
    |> Scope.for_user()
    |> Scope.put_organization(org, membership)
  end

  @doc "Creates a service account in `org`. Returns it with `organization` preloaded."
  def service_account_fixture(org, attrs \\ %{}) do
    attrs = Enum.into(attrs, %{"name" => "agent-#{System.unique_integer([:positive])}"})
    {:ok, sa} = ServiceAccounts.create(org_admin_scope(org), attrs)
    Repo.preload(sa, :organization)
  end

  @doc """
  Issues a token for `service_account`. Defaults: every scope, the default
  expiry. Pass `scopes:` and `expires_at:` (`:never`, a future `DateTime`) to
  change them. Returns `{plaintext, token}`.
  """
  def service_account_token_fixture(service_account, attrs \\ %{}) do
    service_account = Repo.preload(service_account, :organization)

    attrs =
      Enum.into(attrs, %{
        name: "token-#{System.unique_integer([:positive])}",
        scopes: all_token_scopes()
      })

    {:ok, {plaintext, token}} =
      ServiceAccounts.create_token(
        org_admin_scope(service_account.organization),
        service_account,
        attrs
      )

    {plaintext, token}
  end

  @doc "Sets a token's `expires_at` directly, e.g. to the past."
  def set_token_expiry(%ServiceAccountToken{} = token, %DateTime{} = expires_at) do
    token
    |> Ecto.Changeset.change(expires_at: DateTime.truncate(expires_at, :second))
    |> Repo.update!()
  end

  @doc "A service-account scope, as the API auth plug builds it."
  def service_account_scope(service_account, scopes \\ nil) do
    service_account = Repo.preload(service_account, :organization)
    Scope.for_service_account(service_account, scopes || all_token_scopes())
  end
end
