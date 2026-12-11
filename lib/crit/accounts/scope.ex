defmodule Crit.Accounts.Scope do
  @moduledoc """
  Who is acting. Three kinds, never mixed:

    * user: `user` set (`for_user/1`, `for_session/1`)
    * anonymous visitor: `identity` set, or nothing set (`for_visitor/2`)
    * service account: `service_account` + its `organization` + the token's
      `token_scopes` (`for_service_account/2`). `user`, `identity` and
      `membership` stay nil, so `user_id/1` is nil and `org_admin?/1` is false.
  """

  alias Crit.{ServiceAccount, User}
  alias Crit.Organizations.{Organization, OrganizationMembership}

  defstruct user: nil,
            identity: nil,
            display_name: nil,
            role: nil,
            organization: nil,
            membership: nil,
            service_account: nil,
            token_scopes: []

  @type role :: :admin | :user | nil

  @type t :: %__MODULE__{
          user: User.t() | nil,
          identity: String.t() | nil,
          display_name: String.t() | nil,
          role: role(),
          organization: Organization.t() | nil,
          membership: OrganizationMembership.t() | nil,
          service_account: ServiceAccount.t() | nil,
          token_scopes: [String.t()]
        }

  @doc """
  Build scope from a session map.

  Authenticated → `%Scope{user: %User{}, identity: nil, ...}`.
  Anonymous → `%Scope{user: nil, identity: <session uuid>, ...}`.
  Mutually exclusive — never both set.

  Organization is not hydrated here — it comes from the URL slug via
  `on_mount(:ensure_org)` in LiveView routes.
  """
  def for_session(session) when is_map(session) do
    user =
      case Map.get(session, "user_id") do
        nil ->
          nil

        user_id ->
          case Crit.Accounts.get_user(user_id) do
            {:ok, user} -> user
            {:error, :not_found} -> nil
          end
      end

    case user do
      %User{} = user ->
        for_user(user)

      nil ->
        %__MODULE__{
          user: nil,
          identity: Map.get(session, "identity"),
          display_name: Map.get(session, "display_name")
        }
    end
  end

  @doc "Build scope for an unauthenticated visitor (e.g. tests)."
  def for_visitor(identity, display_name \\ nil) when is_binary(identity) do
    %__MODULE__{user: nil, identity: identity, display_name: display_name}
  end

  @doc "Build scope for an authenticated user."
  def for_user(%User{} = user) do
    %__MODULE__{
      user: user,
      identity: nil,
      display_name: display_name_for(user),
      role: user.role
    }
  end

  def for_user(nil), do: %__MODULE__{}

  @doc """
  Build scope for a service account authenticated with a token holding
  `token_scopes`. The service account's organization must be preloaded: it is
  the only org this scope can ever reach.
  """
  def for_service_account(
        %ServiceAccount{organization: %Organization{} = org} = service_account,
        token_scopes
      )
      when is_list(token_scopes) do
    %__MODULE__{
      service_account: service_account,
      organization: org,
      token_scopes: token_scopes,
      display_name: service_account.name <> "[bot]"
    }
  end

  @doc "Replace the user (used by SettingsLive after profile update)."
  def put_user(%__MODULE__{} = scope, %User{} = user) do
    %{scope | user: user, display_name: display_name_for(user), role: user.role}
  end

  @doc "Replace the display name (used by anonymous visitors via /set-name)."
  def put_display_name(%__MODULE__{} = scope, name) when is_binary(name) or is_nil(name) do
    %{scope | display_name: name}
  end

  @doc "Attach an organization + membership to the scope."
  def put_organization(
        %__MODULE__{} = scope,
        %Organization{} = org,
        %OrganizationMembership{} = membership
      ) do
    %{scope | organization: org, membership: membership}
  end

  @doc "Returns the user_id, or nil if anonymous."
  def user_id(%__MODULE__{user: nil}), do: nil
  def user_id(%__MODULE__{user: %User{id: id}}), do: id

  @doc "True if the scope is a service account."
  def service_account?(%__MODULE__{service_account: %ServiceAccount{}}), do: true
  def service_account?(_), do: false

  @doc "Returns the service account id, or nil for users and visitors."
  def service_account_id(%__MODULE__{service_account: %ServiceAccount{id: id}}), do: id
  def service_account_id(%__MODULE__{}), do: nil

  @doc """
  True if a service-account scope's token holds `token_scope` (for example
  `"reviews:write"`). Always false for users and visitors: token scopes only
  narrow service accounts, so callers check `service_account?/1` first.
  """
  def has_scope?(%__MODULE__{service_account: %ServiceAccount{}, token_scopes: scopes}, scope)
      when is_binary(scope),
      do: scope in scopes

  def has_scope?(%__MODULE__{}, _scope), do: false

  @doc "True if the scope has the instance admin role."
  def admin?(%__MODULE__{role: :admin}), do: true
  def admin?(_), do: false

  @doc "True if the current scope is admin of its current organization."
  def org_admin?(%__MODULE__{membership: %OrganizationMembership{role: :admin}}), do: true
  def org_admin?(_), do: false

  @doc "Current organization id, or nil if none is selected."
  def org_id(%__MODULE__{organization: nil}), do: nil
  def org_id(%__MODULE__{organization: %Organization{id: id}}), do: id

  @doc "True if a scope has a currently selected organization."
  def in_org?(%__MODULE__{organization: %Organization{}}), do: true
  def in_org?(_), do: false

  # Public display name. Never falls back to email — comment authors are
  # visible to anyone with the share URL, so leaking an email here would
  # expose private contact info.
  defp display_name_for(%User{name: name}) when is_binary(name) and name != "", do: name
  defp display_name_for(%User{}), do: "User"
end
