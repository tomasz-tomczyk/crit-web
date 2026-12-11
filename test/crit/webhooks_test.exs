defmodule Crit.WebhooksTest do
  # async: false because some tests change the :selfhosted and
  # :webhook_encryption_key app env.
  use Crit.DataCase, async: false

  import Crit.AccountsFixtures
  import Crit.OrganizationsFixtures
  import Crit.ServiceAccountsFixtures

  alias Crit.{Repo, WebhookDelivery, Webhooks}

  defp restore_env(key) do
    previous = Application.get_env(:crit, key)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:crit, key),
        else: Application.put_env(:crit, key, previous)
    end)
  end

  describe "generate_secret/0" do
    test "returns a whsec_ secret that differs each time" do
      a = Webhooks.generate_secret()
      b = Webhooks.generate_secret()

      assert "whsec_" <> _ = a
      assert byte_size(a) > 40
      refute a == b
    end
  end

  describe "encrypt_secret/1 and decrypt_secret/1" do
    test "a secret survives the round trip and is not stored as plaintext" do
      secret = Webhooks.generate_secret()
      encrypted = Webhooks.encrypt_secret(secret)

      refute encrypted =~ secret
      assert {:ok, ^secret} = Webhooks.decrypt_secret(encrypted)
    end

    test "a secret encrypted under another key can't be read" do
      restore_env(:webhook_encryption_key)
      secret = Webhooks.generate_secret()

      Application.put_env(
        :crit,
        :webhook_encryption_key,
        "first-key-" <> String.duplicate("a", 40)
      )

      encrypted = Webhooks.encrypt_secret(secret)

      Application.put_env(
        :crit,
        :webhook_encryption_key,
        "other-key-" <> String.duplicate("b", 40)
      )

      assert :error = Webhooks.decrypt_secret(encrypted)
    end

    test "garbage and nil don't decrypt" do
      assert :error = Webhooks.decrypt_secret("not-a-ciphertext")
      assert :error = Webhooks.decrypt_secret(nil)
    end
  end

  describe "validate_url/1" do
    setup do
      restore_env(:selfhosted)
      :ok
    end

    test "hosted accepts https only" do
      Application.put_env(:crit, :selfhosted, false)

      assert :ok = Webhooks.validate_url("https://hooks.example.com/crit")
      assert {:error, "must be an https URL"} = Webhooks.validate_url("http://hooks.example.com")
    end

    test "self-hosted also accepts http" do
      Application.put_env(:crit, :selfhosted, true)

      assert :ok = Webhooks.validate_url("http://ci.internal/crit")
      assert :ok = Webhooks.validate_url("https://ci.internal/crit")
    end

    test "rejects URLs without a host or with another scheme" do
      Application.put_env(:crit, :selfhosted, true)

      for url <- ["https://", "not a url", "ftp://example.com", "/relative", "", nil] do
        assert {:error, _} = Webhooks.validate_url(url), "expected #{inspect(url)} to fail"
      end
    end
  end

  describe "list_deliveries/3" do
    setup do
      org = organization_fixture(oauth_user_fixture())
      sa = service_account_fixture(org)
      %{org: org, sa: sa}
    end

    defp insert_delivery(sa, attrs) do
      %WebhookDelivery{service_account_id: sa.id}
      |> WebhookDelivery.create_changeset(%{event: "response.submitted", payload: %{"a" => 1}})
      |> Ecto.Changeset.change(attrs)
      |> Repo.insert!()
    end

    test "lists a service account's deliveries, newest first", %{org: org, sa: sa} do
      old = insert_delivery(sa, %{inserted_at: ~U[2026-01-01 00:00:00Z]})
      new = insert_delivery(sa, %{status: :delivered})
      _other = insert_delivery(service_account_fixture(org), %{})

      assert {:ok, [first, second]} = Webhooks.list_deliveries(org_admin_scope(org), sa)
      assert first.id == new.id
      assert second.id == old.id
    end

    test "refuses a plain member", %{org: org, sa: sa} do
      member = oauth_user_fixture()
      membership_fixture(org, member, :member)

      assert {:error, :unauthorized} = Webhooks.list_deliveries(org_scope(member, org), sa)
    end

    test "refuses an admin of another org", %{sa: sa} do
      other_org = organization_fixture(oauth_user_fixture())

      assert {:error, :unauthorized} = Webhooks.list_deliveries(org_admin_scope(other_org), sa)
    end
  end
end
