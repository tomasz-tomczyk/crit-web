defmodule CritWeb.Plugs.RateLimit do
  @moduledoc """
  Configurable per-IP rate limit. Backstop against scanners and runaway clients;
  tighter per-route limits (write API, invalid-token 404s) live alongside
  this and apply on top.

  Options:

    * `:limit`    — requests per minute per IP (default `180`).
    * `:response` — `:text` (default) or `:json`. Sets the body and content-type
      sent on a 429 response. Pass `:json` from API pipelines.
    * `:bucket` — independent rate-limit bucket (default `"global"`).
    * `:methods` — HTTP methods to limit (default all methods).

  Requests carrying a service-account token (`Bearer crit_sa_…`) are keyed on
  a hash of the token instead of the IP: agents often share CI egress IPs,
  and one agent must not use up another's budget. The token is not verified
  here; a made-up one gets a 401 from the auth plug, and those failures are
  throttled per IP (`CritWeb.BearerAuth`).
  """

  import Plug.Conn

  @default_limit 180
  @window :timer.minutes(1)

  def init(opts) do
    response = Keyword.get(opts, :response, :text)

    unless response in [:text, :json],
      do: raise(ArgumentError, ":response must be :text or :json")

    opts
  end

  def call(conn, opts) do
    methods = Keyword.get(opts, :methods)

    if disabled?() || (methods && conn.method not in methods) do
      conn
    else
      limit = Keyword.get(opts, :limit, @default_limit)
      response = Keyword.get(opts, :response, :text)
      bucket = Keyword.get(opts, :bucket, "global")

      case Crit.RateLimit.hit("#{bucket}:#{caller_key(conn)}", @window, limit) do
        {:allow, _} ->
          conn

        {:deny, retry_after} ->
          {content_type, body} = body_for(response)

          conn
          |> put_resp_content_type(content_type)
          |> put_resp_header("retry-after", Integer.to_string(div(retry_after, 1000)))
          |> send_resp(429, body)
          |> halt()
      end
    end
  end

  defp caller_key(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer crit_sa_" <> _ = header] ->
        "sa:" <> (:crypto.hash(:sha256, header) |> Base.url_encode64(padding: false))

      _ ->
        conn.remote_ip |> :inet.ntoa() |> to_string()
    end
  end

  defp body_for(:json), do: {"application/json", ~s({"error":"Too many requests"})}
  defp body_for(:text), do: {"text/plain", "Too many requests"}

  defp disabled? do
    System.get_env("E2E") == "true" or
      Application.get_env(:crit, __MODULE__, [])[:disabled] == true
  end
end
