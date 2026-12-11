defmodule Crit.ServiceAccount do
  @moduledoc """
  A non-human principal owned by one organization. Agents authenticate as a
  service account with a `crit_sa_` token (`Crit.ServiceAccountToken`).

  It is not a user: it has no membership row, no email and no personal
  reviews. Authorization treats it as a separate kind of caller (see
  `Crit.Accounts.Scope.for_service_account/2`).
  """

  use Crit.Schema

  alias Crit.Organizations.Organization

  # Comments show "<name>[bot]" and author names are capped at 40 characters
  # (`Crit.DisplayName`), so the name leaves room for the 5-character suffix.
  @max_name_length 35
  @max_webhook_url_length 2048

  schema "service_accounts" do
    field :name, :string
    field :webhook_url, :string
    field :webhook_secret_encrypted, :binary, redact: true
    field :webhook_disabled_at, :utc_datetime

    belongs_to :organization, Organization
    belongs_to :created_by_user, Crit.User
    has_many :tokens, Crit.ServiceAccountToken

    timestamps(type: :utc_datetime)
  end

  @doc """
  Changeset for creating or renaming a service account. `organization_id`
  and `created_by_user_id` are set by the context, never cast.
  """
  def changeset(service_account, attrs) do
    service_account
    |> cast(attrs, [:name, :webhook_url])
    |> update_change(:name, &String.trim/1)
    |> validate_required([:name])
    |> validate_length(:name, min: 1, max: @max_name_length)
    |> validate_format(:name, ~r/\A[A-Za-z0-9][A-Za-z0-9 ._-]*\z/,
      message: "use letters, numbers, spaces, dots, dashes or underscores"
    )
    |> validate_length(:webhook_url, max: @max_webhook_url_length)
    |> validate_webhook_url()
    |> unique_constraint(:name,
      name: :service_accounts_organization_id_name_index,
      message: "is already used in this organization"
    )
  end

  # Shape check only. The SSRF guard (private ranges, DNS pinning) runs when
  # the URL is saved and again on every delivery, in the webhooks context.
  defp validate_webhook_url(changeset) do
    validate_change(changeset, :webhook_url, fn :webhook_url, url ->
      case URI.parse(url) do
        %URI{scheme: scheme, host: host} when scheme in ["https", "http"] and is_binary(host) ->
          if host == "", do: [webhook_url: "must be an http(s) URL"], else: []

        _ ->
          [webhook_url: "must be an http(s) URL"]
      end
    end)
  end
end
