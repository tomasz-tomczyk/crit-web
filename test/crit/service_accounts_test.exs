defmodule Crit.ServiceAccountsTest do
  use Crit.DataCase, async: true

  import Crit.AccountsFixtures
  import Crit.OrganizationsFixtures
  import Crit.ServiceAccountsFixtures

  alias Crit.{Repo, ServiceAccounts, ServiceAccountToken}

  setup do
    admin = oauth_user_fixture()
    org = organization_fixture(admin)
    other_admin = oauth_user_fixture()
    other_org = organization_fixture(other_admin)

    %{admin: admin, org: org, other_org: other_org}
  end

  describe "create/2" do
    test "an org admin creates a service account owned by the org", %{admin: admin, org: org} do
      assert {:ok, sa} = ServiceAccounts.create(org_admin_scope(org), %{"name" => "ci-bot"})
      assert sa.organization_id == org.id
      assert sa.created_by_user_id == admin.id
      assert sa.name == "ci-bot"
    end

    test "a plain member cannot create one", %{org: org} do
      member = oauth_user_fixture()
      membership_fixture(org, member)

      assert {:error, :unauthorized} =
               ServiceAccounts.create(org_scope(member, org), %{"name" => "ci-bot"})
    end

    test "names are unique per org, ignoring case", %{org: org, other_org: other_org} do
      service_account_fixture(org, %{"name" => "Deploy"})

      assert {:error, changeset} =
               ServiceAccounts.create(org_admin_scope(org), %{"name" => "deploy"})

      assert %{name: [_]} = errors_on(changeset)
      assert {:ok, _} = ServiceAccounts.create(org_admin_scope(other_org), %{"name" => "deploy"})
    end
  end

  describe "create_token/3" do
    setup %{org: org}, do: %{sa: service_account_fixture(org)}

    test "returns a crit_sa_ plaintext once and stores only its hash", %{org: org, sa: sa} do
      assert {:ok, {plaintext, token}} =
               ServiceAccounts.create_token(org_admin_scope(org), sa, %{
                 name: "ci",
                 scopes: ["reviews:read"]
               })

      assert "crit_sa_" <> _ = plaintext
      refute token.token_hash == plaintext
      refute Repo.get!(ServiceAccountToken, token.id).token_hash =~ plaintext
    end

    test "defaults to a 90-day expiry", %{sa: sa} do
      {_plaintext, token} = service_account_token_fixture(sa)
      days = DateTime.diff(token.expires_at, DateTime.utc_now(), :day)
      assert days in 89..90
    end

    test "expires_at: :never makes a token that never expires", %{sa: sa} do
      {_plaintext, token} = service_account_token_fixture(sa, %{expires_at: :never})
      assert token.expires_at == nil
    end

    test "rejects an expiry in the past", %{org: org, sa: sa} do
      past = DateTime.add(DateTime.utc_now(), -1, :day)

      assert {:error, :invalid_expiry} =
               ServiceAccounts.create_token(org_admin_scope(org), sa, %{
                 name: "ci",
                 scopes: ["reviews:read"],
                 expires_at: past
               })
    end

    test "rejects unknown and empty scope lists", %{org: org, sa: sa} do
      scope = org_admin_scope(org)

      assert {:error, changeset} =
               ServiceAccounts.create_token(scope, sa, %{name: "ci", scopes: ["admin:all"]})

      assert %{scopes: [_]} = errors_on(changeset)

      assert {:error, changeset} =
               ServiceAccounts.create_token(scope, sa, %{name: "ci", scopes: []})

      assert %{scopes: [_]} = errors_on(changeset)
    end

    test "an admin of another org cannot issue tokens for this org's account", %{
      sa: sa,
      other_org: other_org
    } do
      assert {:error, :unauthorized} =
               ServiceAccounts.create_token(org_admin_scope(other_org), sa, %{
                 name: "ci",
                 scopes: ["reviews:read"]
               })
    end
  end

  describe "verify_token/1" do
    setup %{org: org}, do: %{sa: service_account_fixture(org)}

    test "a valid token resolves to the service account and its org", %{org: org, sa: sa} do
      {plaintext, _token} = service_account_token_fixture(sa)

      assert {:ok, %{service_account: resolved, token: token}} =
               ServiceAccounts.verify_token(plaintext)

      assert resolved.id == sa.id
      assert resolved.organization.id == org.id
      assert token.scopes == all_token_scopes()
    end

    test "a never-expiring token keeps working", %{sa: sa} do
      {plaintext, _token} = service_account_token_fixture(sa, %{expires_at: :never})
      assert {:ok, _} = ServiceAccounts.verify_token(plaintext)
    end

    test "a revoked token is refused", %{org: org, sa: sa} do
      {plaintext, token} = service_account_token_fixture(sa)
      {:ok, _} = ServiceAccounts.revoke_token(org_admin_scope(org), token.id)

      assert {:error, :revoked} = ServiceAccounts.verify_token(plaintext)
    end

    test "an expired token is refused", %{sa: sa} do
      {plaintext, token} = service_account_token_fixture(sa)
      set_token_expiry(token, DateTime.add(DateTime.utc_now(), -1, :second))

      assert {:error, :expired} = ServiceAccounts.verify_token(plaintext)
    end

    test "unknown, malformed and user-format tokens are invalid" do
      assert {:error, :invalid} = ServiceAccounts.verify_token("crit_sa_not-a-real-token")
      assert {:error, :invalid} = ServiceAccounts.verify_token("crit_sa_")
      assert {:error, :invalid} = ServiceAccounts.verify_token("crit_userlike")
      assert {:error, :invalid} = ServiceAccounts.verify_token("")
    end

    test "last_used_at is written at most every five minutes", %{sa: sa} do
      {plaintext, token} = service_account_token_fixture(sa)
      {:ok, _} = ServiceAccounts.verify_token(plaintext)
      first = Repo.get!(ServiceAccountToken, token.id).last_used_at
      assert first

      recent = DateTime.add(DateTime.utc_now(), -60, :second) |> DateTime.truncate(:second)

      Repo.update!(
        Ecto.Changeset.change(Repo.get!(ServiceAccountToken, token.id), last_used_at: recent)
      )

      {:ok, _} = ServiceAccounts.verify_token(plaintext)
      assert Repo.get!(ServiceAccountToken, token.id).last_used_at == recent

      stale = DateTime.add(DateTime.utc_now(), -600, :second) |> DateTime.truncate(:second)

      Repo.update!(
        Ecto.Changeset.change(Repo.get!(ServiceAccountToken, token.id), last_used_at: stale)
      )

      {:ok, _} = ServiceAccounts.verify_token(plaintext)
      assert DateTime.compare(Repo.get!(ServiceAccountToken, token.id).last_used_at, stale) == :gt
    end
  end

  describe "revoke_token/2" do
    setup %{org: org}, do: %{sa: service_account_fixture(org)}

    test "keeps the row and the first revoked_at", %{org: org, sa: sa} do
      {_plaintext, token} = service_account_token_fixture(sa)

      {:ok, revoked} = ServiceAccounts.revoke_token(org_admin_scope(org), token.id)
      assert revoked.revoked_at
      {:ok, again} = ServiceAccounts.revoke_token(org_admin_scope(org), token.id)
      assert again.revoked_at == revoked.revoked_at
      assert Repo.get(ServiceAccountToken, token.id)
    end

    test "an admin of another org cannot revoke it", %{sa: sa, other_org: other_org} do
      {plaintext, token} = service_account_token_fixture(sa)

      assert {:error, :unauthorized} =
               ServiceAccounts.revoke_token(org_admin_scope(other_org), token.id)

      assert {:ok, _} = ServiceAccounts.verify_token(plaintext)
    end
  end

  describe "expiring_soon/1" do
    test "lists active tokens of the org that expire within 14 days", %{
      org: org,
      other_org: other_org
    } do
      sa = service_account_fixture(org)
      soon = DateTime.add(DateTime.utc_now(), 10, :day)
      later = DateTime.add(DateTime.utc_now(), 20, :day)

      {_, expiring} = service_account_token_fixture(sa, %{expires_at: soon})
      {_, _later} = service_account_token_fixture(sa, %{expires_at: later})
      {_, _never} = service_account_token_fixture(sa, %{expires_at: :never})
      {_, revoked} = service_account_token_fixture(sa, %{expires_at: soon})
      {:ok, _} = ServiceAccounts.revoke_token(org_admin_scope(org), revoked.id)
      {_, expired} = service_account_token_fixture(sa)
      set_token_expiry(expired, DateTime.add(DateTime.utc_now(), -1, :day))

      other_sa = service_account_fixture(other_org)
      {_, _other} = service_account_token_fixture(other_sa, %{expires_at: soon})

      assert {:ok, tokens} = ServiceAccounts.expiring_soon(org_admin_scope(org))
      assert Enum.map(tokens, & &1.id) == [expiring.id]
    end
  end

  describe "list_for_org/1" do
    test "lists only the scope's org's accounts, admins only", %{org: org, other_org: other_org} do
      sa = service_account_fixture(org)
      _other = service_account_fixture(other_org)

      assert {:ok, [listed]} = ServiceAccounts.list_for_org(org_admin_scope(org))
      assert listed.id == sa.id

      member = oauth_user_fixture()
      membership_fixture(org, member)
      assert {:error, :unauthorized} = ServiceAccounts.list_for_org(org_scope(member, org))
    end
  end

  describe "admin rights are read from the database" do
    setup %{org: org} do
      second_admin = oauth_user_fixture()
      membership = membership_fixture(org, second_admin, :admin)
      # The scope an open admin page holds: built while the user was admin.
      stale_scope = org_scope(second_admin, org)
      %{membership: membership, stale_scope: stale_scope, sa: service_account_fixture(org)}
    end

    test "a demoted admin's old scope can no longer create tokens", %{
      membership: membership,
      stale_scope: stale_scope,
      sa: sa
    } do
      membership |> Ecto.Changeset.change(role: :member) |> Repo.update!()

      assert {:error, :unauthorized} =
               ServiceAccounts.create_token(stale_scope, sa, %{
                 name: "late",
                 scopes: all_token_scopes()
               })

      assert {:error, :unauthorized} = ServiceAccounts.create(stale_scope, %{"name" => "late"})
    end

    test "a removed admin's old scope can no longer create tokens", %{
      membership: membership,
      stale_scope: stale_scope,
      sa: sa
    } do
      Repo.delete!(membership)

      assert {:error, :unauthorized} =
               ServiceAccounts.create_token(stale_scope, sa, %{
                 name: "late",
                 scopes: all_token_scopes()
               })
    end
  end
end
