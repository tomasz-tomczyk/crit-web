defmodule Crit.ReviewResponse do
  @moduledoc """
  A reviewer's verdict on one round of a review, like a GitHub PR review.
  Written by exactly one author: a user or a service account.
  """

  use Crit.Schema

  @states [:commented, :approved, :changes_requested]

  schema "review_responses" do
    field :review_round, :integer
    field :state, Ecto.Enum, values: @states
    field :body, :string
    field :submitted_at, :utc_datetime_usec
    # The CLI's local id for a response uploaded by `crit share` (unique per
    # review), and where the response was submitted: "web" or "local".
    field :external_id, :string
    field :origin, :string, default: "web"

    belongs_to :review, Crit.Review
    belongs_to :user, Crit.User
    belongs_to :service_account, Crit.ServiceAccount
    has_many :comments, Crit.Comment, foreign_key: :response_id

    timestamps(type: :utc_datetime)
  end

  def states, do: @states

  @doc "The state values as strings, for params and JSON."
  def state_names, do: Enum.map(@states, &Atom.to_string/1)

  @doc """
  Changeset for a new response. `review_id`, `review_round`, the author and
  `submitted_at` are set by the context.
  """
  def create_changeset(response, attrs) do
    response
    |> cast(attrs, [:state, :body])
    |> validate_required([:state, :review_id, :review_round, :submitted_at])
    |> validate_length(:body, max: 51_200)
    |> check_constraint(:user_id,
      name: :review_responses_one_author_check,
      message: "a response needs exactly one author"
    )
  end

  @doc """
  Changeset for a response imported from a `crit share` payload. The context
  sets `review_id`, the author, `origin` and `external_id`.
  """
  def import_changeset(response, attrs) do
    response
    |> cast(attrs, [:state, :body, :review_round, :submitted_at])
    |> validate_required([:state, :review_id, :review_round, :submitted_at, :external_id])
    |> validate_number(:review_round, greater_than_or_equal_to: 0)
    |> validate_length(:body, max: 51_200)
    |> validate_length(:external_id, max: 255)
    |> unique_constraint([:review_id, :external_id])
    |> check_constraint(:user_id,
      name: :review_responses_one_author_check,
      message: "a response needs exactly one author"
    )
  end
end
