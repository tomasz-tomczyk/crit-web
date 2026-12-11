defmodule Crit.Comment do
  use Crit.Schema

  schema "comments" do
    field :start_line, :integer
    field :end_line, :integer
    field :body, :string
    field :author_identity, :string
    field :author_display_name, :string
    field :review_round, :integer, default: 0
    field :file_path, :string
    field :quote, :string
    field :quote_offset, :integer
    field :anchor, :string
    field :drifted, :boolean, default: false

    field :scope, :string, default: "line"
    field :resolved, :boolean, default: false
    field :resolved_round, :integer
    field :external_id, :string
    field :dom_anchor, :map
    belongs_to :review, Crit.Review
    belongs_to :parent, Crit.Comment
    belongs_to :user, Crit.User
    # Set when a service account wrote the comment. Mutually exclusive with
    # `user_id` (DB check `comments_single_author_check`).
    belongs_to :service_account, Crit.ServiceAccount
    # A pending comment is a draft visible only to its author until the
    # author submits a response, which sets `response_id`.
    field :pending, :boolean, default: false
    belongs_to :response, Crit.ReviewResponse
    has_many :replies, Crit.Comment, foreign_key: :parent_id, preload_order: [asc: :inserted_at]

    timestamps(type: :utc_datetime)
  end

  @doc "Changeset for creating a comment from an imported payload."
  def create_changeset(comment, attrs) do
    comment
    |> cast(attrs, [
      :id,
      :start_line,
      :end_line,
      :body,
      :author_identity,
      :author_display_name,
      :review_round,
      :file_path,
      :quote,
      :quote_offset,
      :anchor,
      :drifted,
      :resolved,
      :resolved_round,
      :scope,
      :external_id,
      :dom_anchor
    ])
    |> validate_required([:body])
    |> validate_inclusion(:scope, ["line", "file", "review"])
    |> validate_line_numbers()
    |> validate_body_length()
    |> validate_length(:author_display_name, max: 40)
    |> validate_length(:file_path, max: 500)
    |> validate_dom_anchor()
  end

  defp validate_dom_anchor(changeset) do
    case get_field(changeset, :dom_anchor) do
      nil ->
        changeset

      %{} = a ->
        if is_binary(a["pathname"]) and is_binary(a["css_selector"]) do
          changeset
        else
          add_error(changeset, :dom_anchor, "requires pathname and css_selector")
        end

      _ ->
        add_error(changeset, :dom_anchor, "must be a map")
    end
  end

  defp validate_line_numbers(changeset) do
    scope = get_field(changeset, :scope) || "line"

    if scope == "line" do
      changeset
      |> validate_number(:start_line, greater_than: 0)
      |> validate_number(:end_line, greater_than: 0)
    else
      changeset
    end
  end

  @doc """
  Changeset for editing only the body of an existing comment. Mirrors the
  `:body` validations in `create_changeset/2` but does not re-validate
  immutable fields (start_line/end_line/scope) which the caller would
  otherwise need to re-pass.
  """
  def body_changeset(comment, attrs) do
    comment
    |> cast(attrs, [:body])
    |> validate_required([:body])
    |> validate_body_length()
  end

  @doc "Changeset for creating a reply (comment with parent_id)."
  def reply_changeset(comment, attrs) do
    comment
    |> cast(attrs, [:body, :author_identity, :author_display_name])
    |> validate_required([:body])
    |> validate_body_length()
    |> validate_length(:author_display_name, max: 40)
  end

  # Reads the configured `max_comment_body_bytes` from the singleton settings
  # row on each call. Single-row Postgres lookup is sub-ms; caching is a
  # future optimisation.
  defp validate_body_length(changeset) do
    max = Crit.Settings.get().max_comment_body_bytes
    kb = div(max, 1024)
    validate_length(changeset, :body, max: max, message: "must be at most #{kb} KB")
  end

  @doc """
  Who wrote the comment: `"service_account"`, `"user"` or `"identity"`
  (an anonymous visitor or an imported comment).
  """
  def author_type(%__MODULE__{service_account_id: id}) when not is_nil(id), do: "service_account"
  def author_type(%__MODULE__{user_id: id}) when not is_nil(id), do: "user"
  def author_type(%__MODULE__{}), do: "identity"
end
