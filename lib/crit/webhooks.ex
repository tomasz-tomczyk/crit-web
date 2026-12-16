defmodule Crit.Webhooks do
  @moduledoc """
  Webhooks for service accounts: the signing secret (generated, encrypted at
  rest), URL validation, and the delivery log. Delivery itself (signing,
  retries, the full SSRF guard) is not built yet.
  """

  import Ecto.Query

  alias Crit.Accounts.Scope
  alias Crit.Repo
  alias Crit.{ServiceAccount, WebhookDelivery}

  @retention_days 30
  @secret_prefix "whsec_"
  @key_salt "crit webhook secret encryption"
  @sign_salt "crit webhook secret signing"
  @default_delivery_limit 50

  def retention_days, do: @retention_days

  ## Secrets

  @doc """
  A new random webhook signing secret (`whsec_` + 32 random bytes). Shown to
  the admin once; stored only through `encrypt_secret/1`.
  """
  def generate_secret do
    @secret_prefix <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
  end

  @doc """
  Encrypts a webhook secret for storage. The key comes from
  `WEBHOOK_ENCRYPTION_KEY`, or from the endpoint's `secret_key_base` when that
  is unset. Changing the key makes stored secrets unreadable, so admins must
  rotate them afterwards.
  """
  def encrypt_secret(plaintext) when is_binary(plaintext) do
    {secret, sign_secret} = keys()
    Plug.Crypto.MessageEncryptor.encrypt(plaintext, secret, sign_secret)
  end

  @doc "Decrypts a stored webhook secret. Returns `{:ok, plaintext}` or `:error`."
  def decrypt_secret(encrypted) when is_binary(encrypted) do
    {secret, sign_secret} = keys()
    Plug.Crypto.MessageEncryptor.decrypt(encrypted, secret, sign_secret)
  end

  def decrypt_secret(_), do: :error

  defp keys do
    base = encryption_key_base()

    {Plug.Crypto.KeyGenerator.generate(base, @key_salt, length: 32),
     Plug.Crypto.KeyGenerator.generate(base, @sign_salt, length: 32)}
  end

  defp encryption_key_base do
    case Application.get_env(:crit, :webhook_encryption_key) do
      key when is_binary(key) and key != "" -> key
      _ -> CritWeb.Endpoint.config(:secret_key_base)
    end
  end

  ## URL validation

  @doc """
  Checks a webhook URL before it is saved. Returns `:ok` or
  `{:error, message}`.

  Today this is a shape check: an absolute URL with a host, `https` on the
  hosted service (`http` is also allowed on self-hosted instances). The SSRF
  guard (DNS resolution, private and metadata ranges) replaces this body
  later; callers already go through this one function.
  """
  def validate_url(url) when is_binary(url) do
    allowed_schemes = if selfhosted?(), do: ["https", "http"], else: ["https"]

    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host}}
      when is_binary(host) and host != "" ->
        if scheme in allowed_schemes, do: :ok, else: {:error, scheme_error()}

      _ ->
        {:error, scheme_error()}
    end
  end

  def validate_url(_), do: {:error, scheme_error()}

  defp scheme_error do
    if selfhosted?(), do: "must be an http(s) URL", else: "must be an https URL"
  end

  defp selfhosted?, do: Application.get_env(:crit, :selfhosted) == true

  ## Delivery log

  @doc """
  The latest deliveries of `service_account`, newest first. Org admins of its
  org only. Options: `:limit` (default #{@default_delivery_limit}).
  """
  def list_deliveries(%Scope{} = scope, %ServiceAccount{} = service_account, opts \\ []) do
    limit = Keyword.get(opts, :limit, @default_delivery_limit)

    if service_account.organization_id == Scope.org_id(scope) and
         Crit.Organizations.admin_now?(scope) do
      deliveries =
        from(d in WebhookDelivery,
          where: d.service_account_id == ^service_account.id,
          order_by: [desc: d.inserted_at, desc: d.id],
          limit: ^limit
        )
        |> Repo.all()

      {:ok, deliveries}
    else
      {:error, :unauthorized}
    end
  end

  @doc """
  Deletes delivery rows inserted more than `days` days ago, whatever their
  status. Returns `{:ok, count}`.
  """
  def delete_old_deliveries(days \\ @retention_days) when is_integer(days) and days > 0 do
    cutoff = DateTime.utc_now() |> DateTime.add(-days, :day) |> DateTime.truncate(:second)

    {count, _} =
      from(d in WebhookDelivery, where: d.inserted_at < ^cutoff)
      |> Repo.delete_all()

    {:ok, count}
  end
end
