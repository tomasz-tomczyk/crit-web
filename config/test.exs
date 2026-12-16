import Config

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
# When E2E=true (Playwright), use a real connection pool so the
# web server process can access the database. ExUnit tests keep the sandbox.
#
# E2E also gets its own database. Its server commits real rows (no sandbox
# rollback), and in crit_test those rows break count- and uniqueness-based
# ExUnit tests on the next `mix test`. The database is shared by every
# worktree, so one local e2e run would break unit tests everywhere.
e2e_mode? = System.get_env("E2E") == "true"

config :crit, Crit.Repo,
  username: "postgres",
  password: "postgres",
  hostname: "localhost",
  port: String.to_integer(System.get_env("DB_PORT", "5432")),
  database:
    "#{if e2e_mode?, do: "crit_e2e", else: "crit_test"}#{System.get_env("MIX_TEST_PARTITION")}",
  pool: if(e2e_mode?, do: DBConnection.ConnectionPool, else: Ecto.Adapters.SQL.Sandbox),
  pool_size: System.schedulers_online() * 2

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :crit, CritWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "Sg3AbYy0ombvmL33BiB7bfASWI/y6HNgUzvV1JFennme5U8HK2EJBDouMeFYehBc",
  # The endpoint :url host is "localhost" by default (config.exs), but the E2E
  # Playwright harness loads the server over http://127.0.0.1 (avoids macOS
  # resolving localhost to IPv6 ::1 while Bandit binds IPv4). With the default
  # check_origin: true, that origin mismatch 403s the LiveView socket (WS AND
  # longpoll) → the LiveView never connects and the review page never renders.
  # Disabling the origin check is safe in test (no real cross-origin risk) and
  # lets the socket accept both 127.0.0.1 and localhost.
  #
  # PHX_HOST opts the host in for the dedicated security/isolation E2E project
  # (playwright.config.ts webServer #2 on port 4004) so the app builds
  # canonical-host-aware URLs and HostGate can compare against conn.host. When
  # unset (default for dev + the regular E2E suite),.Endpoint.url() host stays
  # "localhost" — identical to the previous behavior.
  url: [host: System.get_env("PHX_HOST") || "localhost"],
  check_origin: false,
  server: false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

# Don't start background processes in tests
config :crit, start_changelog: false
config :crit, start_github_stars: false

# Disable global rate limit in tests — shared 127.0.0.1 + persistent ETS would
# trip the limiter across the suite. Plug-specific tests opt back in locally.
config :crit, CritWeb.Plugs.RateLimit, disabled: true
config :crit, CritWeb.Plugs.AuthRateLimit, disabled: true
config :crit, CritWeb.BearerAuth, failure_throttle_disabled: true

# Per-review throttles the API keeps on for ExUnit (tests cover them). The
# Playwright server (E2E=true) turns them off: its specs poll and retry from
# one IP. Read once here, at boot; app code never reads E2E.
config :crit, CritWeb.ApiController, e2e_throttles_disabled: e2e_mode?

# Preview isolation is prod-only (PREVIEW_HOST + PHX_HOST) by default. The
# dedicated security/isolation E2E project opts the test env in via env vars so
# it can bring up a second Phoenix instance with isolation active; nothing
# else exercises this path. When the env vars are unset (default), both stay
# nil → HostGate no-ops and production tests behave identically.
config :crit, :canonical_host, System.get_env("PHX_HOST")
config :crit, :preview_host, System.get_env("PREVIEW_HOST")

config :crit, :oauth_provider,
  strategy: Assent.Strategy.Github,
  client_id: "test_github_client_id",
  client_secret: "test_github_client_secret"

config :bcrypt_elixir, :log_rounds, 4

config :crit, Crit.Mailer, adapter: Swoosh.Adapters.Test

# ExUnit inserts jobs and runs them by hand. The e2e server runs only the
# webhooks queue, so a test receiver gets the deliveries. (This merges into
# config.exs's queue list, so the other queues are paused, not left out.)
# The security e2e server shares the database but sets
# E2E_WEBHOOKS_QUEUE=false: deliveries must run on the server that has the
# webhook test settings (WEBHOOK_ALLOW_PRIVATE_HOSTS, the DNS stub).
if e2e_mode? do
  webhooks_queue =
    if System.get_env("E2E_WEBHOOKS_QUEUE") == "false",
      do: [limit: 5, paused: true],
      else: 5

  config :crit, Oban,
    queues: [
      notifications: [limit: 1, paused: true],
      maintenance: [limit: 1, paused: true],
      webhooks: webhooks_queue
    ],
    plugins: false
else
  config :crit, Oban, testing: :manual, queues: false, plugins: false
end

# Webhook DNS comes from Crit.Webhooks.Resolver.Stub. ExUnit resolves every
# host to a public address unless a test calls Stub.put/2, and never sends
# real requests (Req.Test). The e2e server takes answers from
# WEBHOOK_DNS_STUB ("host=ip[,ip][|next lookup];host2=..."; "*" for any
# host) and falls back to real DNS, so `localhost` receivers work.
config :crit, :webhook_resolver, Crit.Webhooks.Resolver.Stub

webhook_dns_stub =
  if e2e_mode? do
    (System.get_env("WEBHOOK_DNS_STUB") || "")
    |> String.split(";", trim: true)
    |> Map.new(fn entry ->
      [host, answers] = String.split(entry, "=", parts: 2)

      {String.downcase(String.trim(host)),
       answers |> String.split("|") |> Enum.map(&String.split(&1, ",", trim: true))}
    end)
  else
    %{"*" => [["93.184.216.34"]]}
  end

config :crit, :webhook_dns_stub, webhook_dns_stub
config :crit, :webhook_req_options, if(e2e_mode?, do: [], else: [plug: {Req.Test, Crit.Webhooks}])
