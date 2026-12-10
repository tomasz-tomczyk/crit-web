defmodule Crit.Webhooks.CleanupWorkerTest do
  use Crit.DataCase, async: true
  use Oban.Testing, repo: Crit.Repo

  import Crit.AccountsFixtures
  import Crit.OrganizationsFixtures
  import Crit.ServiceAccountsFixtures

  alias Crit.{Repo, WebhookDelivery}
  alias Crit.Webhooks.CleanupWorker

  defp delivery_fixture(sa, inserted_at) do
    %WebhookDelivery{service_account_id: sa.id}
    |> WebhookDelivery.create_changeset(%{event: "response.submitted", payload: %{"ok" => true}})
    |> Ecto.Changeset.put_change(:inserted_at, DateTime.truncate(inserted_at, :second))
    |> Repo.insert!()
  end

  test "deletes deliveries older than 30 days and keeps newer ones" do
    sa = oauth_user_fixture() |> organization_fixture() |> service_account_fixture()
    old = delivery_fixture(sa, DateTime.add(DateTime.utc_now(), -31, :day))
    recent = delivery_fixture(sa, DateTime.add(DateTime.utc_now(), -29, :day))

    assert :ok = perform_job(CleanupWorker, %{})

    refute Repo.get(WebhookDelivery, old.id)
    assert Repo.get(WebhookDelivery, recent.id)
  end

  test "deleting a service account deletes its deliveries" do
    sa = oauth_user_fixture() |> organization_fixture() |> service_account_fixture()
    delivery = delivery_fixture(sa, DateTime.utc_now())

    Repo.delete!(sa)

    refute Repo.get(WebhookDelivery, delivery.id)
  end
end
