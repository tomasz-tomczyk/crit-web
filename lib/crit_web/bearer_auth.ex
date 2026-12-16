defmodule CritWeb.BearerAuth do
  @moduledoc """
  Resolves an `Authorization: Bearer` token to a `%Scope{}` for the API auth
  plugs (`CritWeb.Plugs.ApiAuth`, `CritWeb.Plugs.RequireBearerAuth`).

  Two token kinds:

    * `crit_sa_…`: a service-account token (`Crit.ServiceAccounts`). Any
      failure (unknown, revoked, expired) is a 401 in every mode, so a cut-off
      agent fails loudly instead of carrying on as an anonymous caller.
    * `crit_…`: a user's CLI token (`Crit.Accounts`). Failure handling is up
      to the plug (hosted `ApiAuth` lets it through as anonymous).

  The `Authorization` header is read by `from_conn/1`, the one parser both
  plugs use. The scheme is case-insensitive (`bearer`, `BEARER`). Two or more
  `Authorization` headers, or a header that carries a `crit_sa_` value that
  does not verify (whatever its scheme), are always a 401: an agent must never
  end up anonymous because of how it spelled the header.

  Failed attempts are counted per IP; past the limit the caller gets a 429.
  """

  import Plug.Conn

  alias Crit.Accounts
  alias Crit.Accounts.Scope
  alias Crit.ServiceAccounts

  @failure_window :timer.minutes(5)
  @failure_limit 30

  @service_prefix "crit_sa_"

  @type error ::
          {:error, :invalid}
          | {:error, {:service_account, atom()}}
          | {:error, :multiple_headers}

  @doc """
  Reads the `Authorization` header(s) and resolves the bearer token.

    * `:none` — no header, or a non-bearer scheme with no `crit_sa_` value.
    * `{:ok, scope, token}` — a valid token.
    * `{:error, :invalid}` — a bad *user* token; the plug decides.
    * any other error — must be a 401 in every mode.
  """
  @spec from_conn(Plug.Conn.t()) :: :none | {:ok, Scope.t(), String.t()} | error()
  def from_conn(conn) do
    case get_req_header(conn, "authorization") do
      [] -> :none
      [value] -> from_header(value)
      [_, _ | _] -> {:error, :multiple_headers}
    end
  end

  @doc """
  Returns `{:ok, token}` when the single `Authorization` header uses the
  bearer scheme (any case), else `:error`. Does not verify the token.
  """
  @spec bearer_token(Plug.Conn.t()) :: {:ok, String.t()} | :error
  def bearer_token(conn) do
    case get_req_header(conn, "authorization") do
      [value] -> parse_bearer(value)
      _ -> :error
    end
  end

  defp from_header(value) do
    case parse_bearer(value) do
      {:ok, token} ->
        case resolve(token) do
          {:ok, scope} -> {:ok, scope, token}
          {:error, :invalid} -> invalid(value)
          {:error, _} = error -> error
        end

      :error ->
        if String.contains?(value, @service_prefix),
          do: {:error, {:service_account, :invalid}},
          else: :none
    end
  end

  # A bearer value that is not itself a service token but still carries one
  # (e.g. "Bearer x crit_sa_…") is treated as a failed service token.
  defp invalid(value) do
    if String.contains?(value, @service_prefix),
      do: {:error, {:service_account, :invalid}},
      else: {:error, :invalid}
  end

  defp parse_bearer(value) do
    case String.split(String.trim(value), ~r/\s+/, parts: 2) do
      [scheme, token] ->
        if String.downcase(scheme) == "bearer", do: {:ok, String.trim(token)}, else: :error

      _ ->
        :error
    end
  end

  @doc """
  Returns `{:ok, scope}` or an error. `{:error, {:service_account, reason}}`
  means the caller presented a service token that failed; it must get a 401.
  """
  @spec resolve(String.t()) :: {:ok, Scope.t()} | error()
  def resolve(token) when is_binary(token) do
    if ServiceAccounts.service_token?(token) do
      case ServiceAccounts.verify_token(token) do
        {:ok, %{service_account: sa, token: record}} ->
          {:ok, Scope.for_service_account(sa, record.scopes)}

        # A user token is "crit_" plus random base64url, so it can start with
        # "crit_sa_" by chance. Try it as a user token before rejecting.
        {:error, reason} ->
          case Accounts.verify_token(token) do
            {:ok, user} -> {:ok, Scope.for_user(user)}
            {:error, :invalid} -> {:error, {:service_account, reason}}
          end
      end
    else
      case Accounts.verify_token(token) do
        {:ok, user} -> {:ok, Scope.for_user(user)}
        {:error, :invalid} -> {:error, :invalid}
      end
    end
  end

  @doc """
  Assigns the resolved scope. User tokens also get the legacy
  `:current_user` assign.
  """
  def assign_scope(conn, %Scope{user: nil} = scope), do: assign(conn, :current_scope, scope)

  def assign_scope(conn, %Scope{user: user} = scope) do
    conn
    |> assign(:current_scope, scope)
    |> assign(:current_user, user)
  end

  @doc """
  Halts with a JSON 401 for a rejected token, or a 429 once this IP has
  failed too often.
  """
  def reject(conn, reason) do
    ip = conn.remote_ip |> :inet.ntoa() |> to_string()

    case hit_failure(ip) do
      {:allow, _} ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(401, Jason.encode!(%{error: message(reason)}))
        |> halt()

      {:deny, retry_after} ->
        conn
        |> put_resp_content_type("application/json")
        |> put_resp_header("retry-after", Integer.to_string(div(retry_after, 1000)))
        |> send_resp(429, ~s({"error":"Too many requests"}))
        |> halt()
    end
  end

  defp hit_failure(ip) do
    if disabled?(),
      do: {:allow, 0},
      else: Crit.RateLimit.hit("bad_bearer:#{ip}", @failure_window, @failure_limit)
  end

  # Set only in config/test.exs, which the Playwright server also runs on.
  defp disabled? do
    Application.get_env(:crit, __MODULE__, [])[:failure_throttle_disabled] == true
  end

  defp message({:service_account, reason}), do: message(reason)
  defp message(:multiple_headers), do: "multiple authorization headers"
  defp message(:revoked), do: "token revoked"
  defp message(:expired), do: "token expired"
  defp message(_), do: "invalid token"
end
