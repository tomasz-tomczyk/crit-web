defmodule CritWeb.Plugs.ApiAuth do
  @moduledoc """
  Optional bearer auth for the `/api` pipeline. Assigns `:current_scope`
  (and `:current_user` for user tokens) when a token is valid.

  A missing or invalid **user** token lets the request through as anonymous,
  except on self-hosted instances with OAuth, which return 401. A service
  token (`crit_sa_…`) that is unknown, revoked or expired, or more than one
  `Authorization` header, is always a 401. See `CritWeb.BearerAuth.from_conn/1`.
  """

  import Plug.Conn

  alias Crit.Config
  alias CritWeb.BearerAuth

  def init(opts), do: opts

  def call(conn, _opts) do
    case BearerAuth.from_conn(conn) do
      {:ok, scope, _token} ->
        BearerAuth.assign_scope(conn, scope)

      {:error, :invalid} ->
        if Config.selfhosted_oauth?(), do: BearerAuth.reject(conn, :invalid), else: conn

      # A bad service token or several Authorization headers: never anonymous.
      {:error, reason} ->
        BearerAuth.reject(conn, reason)

      :none ->
        if Config.selfhosted_oauth?() do
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(401, ~s({"error":"authentication required"}))
          |> halt()
        else
          conn
        end
    end
  end
end
