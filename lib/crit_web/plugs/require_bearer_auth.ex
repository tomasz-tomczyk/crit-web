defmodule CritWeb.Plugs.RequireBearerAuth do
  @moduledoc """
  Plug that always enforces Bearer token authentication.

  Unlike `ApiAuth` which is conditional on self-hosted mode, this plug
  unconditionally requires a valid Bearer token. Used for endpoints like
  `/api/auth/whoami` and `/api/auth/token` where authentication is always required.

  Assigns `:current_scope` and `:current_token`, plus `:current_user` for
  user tokens. Service tokens resolve to a service-account scope.
  """

  import Plug.Conn

  alias CritWeb.BearerAuth

  def init(opts), do: opts

  def call(conn, _opts) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] ->
        case BearerAuth.resolve(token) do
          {:ok, scope} ->
            conn
            |> BearerAuth.assign_scope(scope)
            |> assign(:current_token, token)

          {:error, reason} ->
            BearerAuth.reject(conn, reason)
        end

      _ ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(401, ~s({"error":"authentication required"}))
        |> halt()
    end
  end
end
