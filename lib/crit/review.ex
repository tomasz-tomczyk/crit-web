defmodule Crit.Review do
  use Crit.Schema
  use Flop.Schema

  # Cursor pagination for `GET /api/reviews`. Order is fixed (newest first);
  # nothing is client-filterable or client-sortable.
  @flop_options [
    filterable: [],
    sortable: [:inserted_at],
    default_order: %{order_by: [:inserted_at], order_directions: [:desc]},
    tiebreaker: {:primary_key, :desc},
    default_limit: 50,
    max_limit: 500,
    pagination_types: [:first],
    default_pagination_type: :first
  ]

  schema "reviews" do
    field :token, :string
    field :delete_token, :string
    field :last_activity_at, :utc_datetime
    field :review_round, :integer, default: 0
    field :cli_args, {:array, :string}, default: []
    field :title, :string
    field :repo_name, :string
    field :visibility, Ecto.Enum, values: [:unlisted, :public, :organization], default: :unlisted

    field :comment_policy, Ecto.Enum,
      values: [:open, :logged_in_only, :disallowed],
      default: :open

    field :review_type, Ecto.Enum, values: [:files, :preview], default: :files

    belongs_to :user, Crit.User, type: :binary_id
    belongs_to :organization, Crit.Organizations.Organization, type: :binary_id
    # Set when a service account created the review. Mutually exclusive with
    # `user_id` (DB check `reviews_single_owner_check`).
    belongs_to :service_account, Crit.ServiceAccount, type: :binary_id

    has_many :comments, Crit.Comment
    has_many :round_snapshots, Crit.ReviewRoundSnapshot

    field :files, {:array, :map}, virtual: true, default: []

    timestamps(type: :utc_datetime)
  end

  @max_cli_args 64
  @max_cli_arg_bytes 256
  @max_repo_name_length 255

  @doc "Changeset for creating a new review."
  def create_changeset(review, attrs) do
    review
    |> cast(attrs, [:review_round, :cli_args, :review_type])
    |> validate_cli_args()
    |> cast_repo_name(attrs)
    |> put_token()
    |> put_delete_token()
    |> put_last_activity_at()
  end

  @doc """
  Changeset for updating an existing review's mutable fields.

  Validates `cli_args` to prevent unbounded writes from the share-update API path
  (`PUT /api/reviews/:token`), mirroring the protection on `create_changeset/2`.
  `review_round` is included because the upsert flow bumps it on content change.
  """
  def update_changeset(review, attrs) do
    review
    |> cast(attrs, [:review_round, :cli_args, :comment_policy])
    |> validate_cli_args()
    |> cast_repo_name(attrs)
    |> validate_inclusion(:comment_policy, [:open, :logged_in_only, :disallowed])
  end

  @doc "Changeset for owner-driven visibility updates."
  def visibility_changeset(review, attrs) do
    review
    |> cast(attrs, [:visibility])
    |> validate_required([:visibility])
    |> validate_inclusion(:visibility, [:unlisted, :public])
  end

  @doc "Changeset for setting organization-scoped fields on a review."
  def organization_changeset(review, attrs) do
    review
    |> cast(attrs, [:organization_id, :visibility])
    |> validate_org_visibility()
  end

  defp validate_org_visibility(changeset) do
    visibility = get_field(changeset, :visibility)
    org_id = get_field(changeset, :organization_id)

    if visibility == :organization and is_nil(org_id) do
      add_error(changeset, :organization_id, "is required when visibility is :organization")
    else
      changeset
    end
  end

  @doc """
  Normalizes the `repo_name` a share sends.

  Returns `{:ok, name}` with the name trimmed, `{:ok, nil}` for `nil` or a
  blank value (which clears it), or `:error` for a value this server does not
  store: not a string, invalid UTF-8, control or bidi characters, or more
  than 255 codepoints (the `varchar(255)` column counts codepoints). The
  share API treats `repo_name` as a display hint, like a file's `lang`, so
  callers drop an `:error` value instead of failing the share.
  """
  def normalize_repo_name(nil), do: {:ok, nil}

  def normalize_repo_name(value) when is_binary(value) do
    with true <- String.valid?(value),
         trimmed = String.trim(value),
         false <- Regex.match?(~r/[\p{Cc}\x{202A}-\x{202E}\x{2066}-\x{2069}]/u, trimmed),
         true <- length(String.codepoints(trimmed)) <= @max_repo_name_length do
      {:ok, if(trimmed == "", do: nil, else: trimmed)}
    else
      _ -> :error
    end
  end

  def normalize_repo_name(_value), do: :error

  # `repo_name` is optional: plan sessions and older CLIs do not send it.
  # A blank value clears it. Callers normalize first; the error here is a
  # backstop so an unchecked value never reaches the database.
  defp cast_repo_name(changeset, attrs) do
    changeset = cast(changeset, attrs, [:repo_name])

    case fetch_change(changeset, :repo_name) do
      {:ok, value} ->
        case normalize_repo_name(value) do
          {:ok, name} -> put_change(changeset, :repo_name, name)
          :error -> add_error(changeset, :repo_name, "is invalid")
        end

      :error ->
        changeset
    end
  end

  defp validate_cli_args(changeset) do
    validate_change(changeset, :cli_args, fn :cli_args, args ->
      cond do
        not is_list(args) ->
          [cli_args: "must be a list of strings"]

        length(args) > @max_cli_args ->
          [cli_args: "may not contain more than #{@max_cli_args} entries"]

        Enum.any?(args, fn a -> not is_binary(a) end) ->
          [cli_args: "must contain only strings"]

        Enum.any?(args, fn a -> byte_size(a) > @max_cli_arg_bytes end) ->
          [cli_args: "each entry may not exceed #{@max_cli_arg_bytes} bytes"]

        true ->
          []
      end
    end)
  end

  defp put_token(changeset) do
    put_change(changeset, :token, Nanoid.generate(21))
  end

  defp put_delete_token(changeset) do
    put_change(changeset, :delete_token, Nanoid.generate(21))
  end

  defp put_last_activity_at(changeset) do
    put_change(changeset, :last_activity_at, DateTime.utc_now() |> DateTime.truncate(:second))
  end
end
