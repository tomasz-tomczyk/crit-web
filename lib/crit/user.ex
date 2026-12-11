defmodule Crit.User do
  use Crit.Schema

  schema "users" do
    field :provider, :string
    field :provider_uid, :string
    field :email, :string
    field :name, :string
    field :avatar_url, :string
    field :role, Ecto.Enum, values: [:admin, :user], default: :user
    embeds_one :preferences, Crit.User.Preferences, on_replace: :update, defaults_to_struct: true
    field :hashed_password, :string, redact: true
    field :password, :string, virtual: true, redact: true
    field :current_password, :string, virtual: true, redact: true

    timestamps(type: :utc_datetime)
  end

  @doc """
  Changeset for users created via OAuth (`provider` + `provider_uid` required).
  Includes `:name` for first-insert.

  The provider's name is not the person's choice, so a trailing `[bot]` (which
  marks service accounts) is stripped instead of failing sign-in. A name that
  is only `[bot]` becomes `nil` (shown as "User").
  """
  def oauth_changeset(user, attrs) do
    user
    |> cast(attrs, [:provider, :provider_uid, :email, :name, :avatar_url])
    |> update_change(:name, &Crit.DisplayName.strip_bot_suffix/1)
    |> validate_required([:provider, :provider_uid])
    |> validate_length(:name, max: 80)
    |> validate_not_bot_name()
    |> downcase_email()
    |> unique_constraint([:provider, :provider_uid])
    |> unique_constraint(:email, name: :users_email_lower_idx)
  end

  @doc """
  Changeset for users updated via OAuth on subsequent logins.

  Excludes `:name` so a user-edited display name is not clobbered by the
  OAuth profile on every login.
  """
  def oauth_update_changeset(user, attrs) do
    user
    |> cast(attrs, [:provider, :provider_uid, :email, :avatar_url])
    |> validate_required([:provider, :provider_uid])
    |> downcase_email()
    |> unique_constraint([:provider, :provider_uid])
    |> unique_constraint(:email, name: :users_email_lower_idx)
  end

  @doc "Changeset for local-auth registration (email + password, optional display name)."
  def registration_changeset(user, attrs, opts \\ []) do
    user
    |> cast(attrs, [:email, :password, :name])
    |> validate_email()
    |> validate_password(opts)
    |> validate_length(:name, max: 80)
    |> validate_not_bot_name()
    |> unique_constraint(:email, name: :users_email_lower_idx)
  end

  @doc """
  Changeset for the combined Profile form (display name + email).

  - `:name` — optional, max 80 chars.
  - `:email` — only validated when present in `attrs` (so a name-only form
    submission is allowed when the email field is hidden, e.g. for OAuth users).
  """
  def profile_changeset(user, attrs) do
    changeset =
      user
      |> cast(attrs, [:name, :email])
      |> validate_length(:name, max: 80)
      |> validate_not_bot_name()

    if Map.has_key?(attrs, "email") or Map.has_key?(attrs, :email) do
      changeset
      |> validate_email()
      |> unique_constraint(:email, name: :users_email_lower_idx)
    else
      changeset
    end
  end

  @doc "Changeset for changing a user's password."
  def password_changeset(user, attrs, opts \\ []) do
    user
    |> cast(attrs, [:password])
    |> validate_confirmation(:password, message: "does not match password")
    |> validate_password(opts)
  end

  @doc "Changeset for typed user-controlled preferences."
  def settings_changeset(user, attrs) do
    user
    |> cast(attrs, [])
    |> cast_embed(:preferences, with: &Crit.User.Preferences.changeset/2, required: true)
  end

  @doc """
  Programmatic role-assignment changeset. Used only by
  `Crit.Accounts.apply_role_for_email/1` — `:role` is never user-supplied.
  """
  def role_changeset(user, attrs) do
    user |> cast(attrs, [:role])
  end

  @doc "Verifies a plaintext password against the stored hash."
  def valid_password?(%__MODULE__{hashed_password: hashed}, password)
      when is_binary(hashed) and byte_size(password) > 0 do
    Bcrypt.verify_pass(password, hashed)
  end

  def valid_password?(_, _) do
    Bcrypt.no_user_verify()
    false
  end

  @doc "Validates the current password by adding an error to the changeset if invalid."
  def validate_current_password(changeset, password) do
    changeset = cast(changeset, %{current_password: password}, [:current_password])

    if valid_password?(changeset.data, password) do
      changeset
    else
      add_error(changeset, :current_password, "is not valid")
    end
  end

  defp validate_email(changeset) do
    changeset
    |> validate_required([:email])
    |> validate_format(:email, ~r/^[^\s]+@[^\s]+$/, message: "must have the @ sign and no spaces")
    |> validate_length(:email, max: 160)
    |> downcase_email()
  end

  defp downcase_email(changeset) do
    update_change(changeset, :email, fn
      nil -> nil
      e -> String.downcase(e)
    end)
  end

  defp validate_password(changeset, opts) do
    changeset
    |> validate_required([:password])
    |> validate_length(:password, min: 8, max: 72, count: :bytes)
    |> maybe_hash_password(opts)
  end

  defp maybe_hash_password(changeset, opts) do
    hash? = Keyword.get(opts, :hash_password, true)
    password = get_change(changeset, :password)

    if hash? && password && changeset.valid? do
      changeset
      |> put_change(:hashed_password, Bcrypt.hash_pwd_salt(password))
      |> delete_change(:password)
    else
      changeset
    end
  end

  @email_re ~r/^[^\s@]+@[^\s@]+\.[^\s@]+$/

  @doc """
  Changeset for users created from a trusted SSO reverse-proxy header.
  Uses `provider="trusted_proxy"` and `provider_uid=email` (lowercased) so
  the existing `(provider, provider_uid)` unique index doubles as a uniqueness
  constraint on email for these users.
  """
  def trusted_proxy_changeset(user, %{email: email}) when is_binary(email) do
    name = email |> default_name_from_email() |> Crit.DisplayName.strip_bot_suffix()

    user
    |> cast(%{email: email, name: name}, [:email, :name])
    |> put_change(:provider, "trusted_proxy")
    |> put_change(:provider_uid, email)
    |> validate_required([:email])
    |> validate_format(:email, @email_re)
    |> validate_length(:email, max: 320)
    |> unique_constraint([:provider, :provider_uid])
  end

  def trusted_proxy_changeset(user, _attrs) do
    user
    |> cast(%{}, [])
    |> add_error(:email, "can't be blank")
  end

  defp default_name_from_email(email) do
    email
    |> String.split("@", parts: 2)
    |> List.first()
  end

  # "[bot]" marks service accounts on comments, so people can't end their
  # name with it. OAuth inserts strip the suffix first (the provider's name is
  # not a choice), then run this as a backstop.
  defp validate_not_bot_name(changeset) do
    validate_change(changeset, :name, fn :name, name ->
      if Crit.DisplayName.reserved?(name),
        do: [name: "can't end in [bot]"],
        else: []
    end)
  end
end
