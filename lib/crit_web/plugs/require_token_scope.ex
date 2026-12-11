defmodule CritWeb.Plugs.RequireTokenScope do
  @moduledoc """
  Per-action token-scope check for service-account callers. Users and
  anonymous callers pass through untouched: token scopes only narrow
  service accounts.

  Use it in a controller with a map of action to the scopes it needs:

      plug CritWeb.Plugs.RequireTokenScope,
        create: ["reviews:write"],
        document: ["reviews:read"]

  A service account gets a 403 when its token lacks a listed scope, and on
  any action missing from the map (deny by default). An action mapped to
  `[]` is open to every service token.
  """

  import Plug.Conn

  alias Crit.Accounts.Scope

  def init(opts), do: Map.new(opts)

  def call(conn, required_by_action) do
    scope = conn.assigns[:current_scope]

    if scope && Scope.service_account?(scope) do
      action = Phoenix.Controller.action_name(conn)

      case Map.fetch(required_by_action, action) do
        {:ok, required} ->
          case Enum.reject(required, &Scope.has_scope?(scope, &1)) do
            [] -> conn
            missing -> forbid(conn, "insufficient_scope", missing)
          end

        :error ->
          forbid(conn, "not_allowed_for_service_accounts", [])
      end
    else
      conn
    end
  end

  defp forbid(conn, error, missing) do
    body =
      case missing do
        [] -> %{error: error}
        missing -> %{error: error, required_scopes: missing}
      end

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(403, Jason.encode!(body))
    |> halt()
  end
end
