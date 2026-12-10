defmodule Crit.ServiceAccountToken do
  @moduledoc """
  A bearer token for a service account. The plaintext (`crit_sa_…`) is shown
  once; only its SHA-256 is stored. Revoking sets `revoked_at` and keeps the
  row so the history stays. `expires_at` nil means the token never expires.
  """

  use Crit.Schema

  @scopes ~w(reviews:read reviews:write reviews:delete comments:read comments:write)

  schema "service_account_tokens" do
    field :name, :string
    field :token_hash, :string, redact: true
    field :scopes, {:array, :string}, default: []
    field :expires_at, :utc_datetime
    field :last_used_at, :utc_datetime
    field :revoked_at, :utc_datetime

    belongs_to :service_account, Crit.ServiceAccount

    timestamps(type: :utc_datetime)
  end

  @doc "Every scope a service token can hold."
  def valid_scopes, do: @scopes

  @doc "Changeset for a new token. `token_hash` and `expires_at` are set by the context."
  def create_changeset(token, attrs) do
    token
    |> cast(attrs, [:name, :scopes])
    |> update_change(:name, &String.trim/1)
    |> validate_required([:name, :token_hash])
    |> validate_length(:name, min: 1, max: 64)
    |> validate_subset(:scopes, @scopes)
    |> update_change(:scopes, &Enum.uniq/1)
    |> validate_has_scope()
    |> unique_constraint(:token_hash)
    |> check_constraint(:scopes, name: :service_account_tokens_scopes_check)
  end

  # `validate_length/3` only checks changes, and `[]` equals the field's
  # default, so an empty list would never be a change. Check the field.
  defp validate_has_scope(changeset) do
    case get_field(changeset, :scopes) do
      [_ | _] -> changeset
      _ -> add_error(changeset, :scopes, "pick at least one scope")
    end
  end

  @doc "True when the token is neither revoked nor expired at `now`."
  def active?(%__MODULE__{revoked_at: nil, expires_at: nil}, _now), do: true

  def active?(%__MODULE__{revoked_at: nil, expires_at: %DateTime{} = expires_at}, now),
    do: DateTime.compare(expires_at, now) == :gt

  def active?(%__MODULE__{}, _now), do: false
end
