defmodule CritWeb.AuthApiController do
  use CritWeb, :controller

  alias Crit.Accounts
  alias Crit.Accounts.Scope

  # whoami and orgs answer for any service token (no scope needed). Token
  # management is user-only: `revoke` is not listed, so it is refused.
  plug CritWeb.Plugs.RequireTokenScope, whoami: [], orgs: []

  @doc """
  GET /api/auth/whoami — who the bearer token belongs to.

  A user gets `{type: "user", id, name, email}`. A service account gets
  `{type: "service_account", name, org: {name, slug}}`, with no `id`: the
  crit CLI calls whoami on `crit share` and caches an `id` as the user id.
  """
  def whoami(conn, _params) do
    case conn.assigns.current_scope do
      %Scope{service_account: %Crit.ServiceAccount{} = sa, organization: org} ->
        json(conn, %{
          type: "service_account",
          name: sa.name,
          org: %{name: org.name, slug: org.slug}
        })

      %Scope{user: user} ->
        json(conn, %{type: "user", id: user.id, name: user.name, email: user.email})
    end
  end

  @doc """
  GET /api/auth/orgs — the caller's organizations. A service account has
  exactly one: the org that owns it.
  """
  def orgs(conn, _params) do
    case conn.assigns.current_scope do
      %Scope{service_account: %Crit.ServiceAccount{}, organization: org} ->
        json(conn, [%{name: org.name, slug: org.slug, role: "service_account"}])

      %Scope{} = scope ->
        orgs = Crit.Organizations.list_user_organizations(scope)

        json(
          conn,
          Enum.map(orgs, fn org ->
            %{name: org.name, slug: org.slug, role: org.role}
          end)
        )
    end
  end

  @doc """
  DELETE /api/auth/token — revokes the Bearer token used to authenticate this request.

  Idempotent: returns 204 even if the token is already gone. Service tokens
  get a 403 (an org admin revokes them in the org settings).
  """
  def revoke(conn, _params) do
    Accounts.revoke_token_by_plaintext(conn.assigns.current_token)
    send_resp(conn, 204, "")
  end
end
