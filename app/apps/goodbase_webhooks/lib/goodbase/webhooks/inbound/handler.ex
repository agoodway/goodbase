defmodule GoodBase.Webhooks.Inbound.Handler do
  @moduledoc """
  Behaviour and `use` macro for inbound webhook handler modules.

  A product implements one module per inbound webhook integration and lists
  it in `config :goodbase_webhooks, GoodBase.Webhooks.Inbound, handlers: [...]`:

      defmodule MyApp.Webhooks.Resend do
        use GoodBase.Webhooks.Inbound.Handler,
          key: "resend",
          name: "Resend",
          description: "Receives email delivery and bounce events."

        @impl true
        def handle_event(%{event_type: "email.bounced", payload: payload}) do
          MyApp.Mail.mark_bounced(payload["data"]["to"])
          :ok
        end

        def handle_event(_event), do: :ignore
      end

  Options for `use GoodBase.Webhooks.Inbound.Handler`:

    * `:key` (required) - lowercase identifier (`[a-z][a-z0-9_]{0,62}`) stored
      on endpoints and events; never rename it.
    * `:name` (required) - display name shown in the handler picker.
    * `:description` (optional, default `""`) - short description for operators.
    * `:sensitive_headers` - additional request headers to omit from storage.
    * `:scope` (optional, default `:installation`) - where the handler may be
      used:
      - `:installation` - installation-wide superadmin receivers only
      - `:account` - account-scoped receivers only
      - `:both` - both installation-wide and account-scoped receivers
    * `:verifier` (optional, default `:standard_webhooks`) - pins the
      verification strategy for endpoints using this handler:
      - `:standard_webhooks` or `{:standard_webhooks, timestamp_tolerance_seconds: 300}`
      - `{:hmac_sha256, header: "x-signature", prefix: "sha256=", encoding: :hex}`
        (with optional `:timestamp_header` and `:timestamp_tolerance_seconds`)
      - `:bearer`
      - `{:header_secret, header: "x-webhook-secret"}`
      - `:custom` (handler must implement `verify/3`)
      - `:configurable` (operator picks a built-in verifier per endpoint)
  """

  @type scope :: :installation | :account | :both
  @type target_scope :: :installation | :account

  @type verifier_spec ::
          :standard_webhooks
          | {:standard_webhooks, keyword()}
          | {:hmac_sha256, keyword()}
          | :bearer
          | {:header_secret, keyword()}
          | :custom
          | :configurable

  @type handle_result ::
          :ok
          | :ignore
          | {:error, :permanent, term()}
          | {:error, term()}

  @type challenge_result ::
          :continue
          | {:respond, pos_integer(), [{String.t(), String.t()}], binary()}

  @scopes [:installation, :account, :both]

  @doc "Stable lowercase key stored on endpoints and events."
  @callback key() :: String.t()

  @doc "Human-readable name shown in the handler picker."
  @callback name() :: String.t()

  @doc "Optional description shown in the handler picker."
  @callback description() :: String.t()

  @doc "Receiver scope eligibility: `:installation` (default), `:account`, or `:both`."
  @callback scope() :: scope()

  @doc "Verification strategy pinned by this handler, or `:configurable`."
  @callback verifier() :: verifier_spec()

  @doc "Processes a verified inbound webhook event inside `ProcessJob`."
  @callback handle_event(map()) :: handle_result()

  @doc """
  Custom verification hook (required when `verifier: :custom`). Receives the
  request `conn`, exact `raw_body`, and the endpoint's active `secrets` list
  (`[current]` or `[current, previous]` during a rotation overlap).
  """
  @callback verify(Plug.Conn.t(), binary(), [String.t()]) ::
              :ok | {:ok, map()} | {:error, atom()}

  @doc """
  Optional hook returning `%{external_id: ..., event_type: ...}` to override
  or supplement verifier-extracted metadata.
  """
  @callback extract_metadata(Plug.Conn.t(), map() | nil) ::
              %{
                optional(:external_id) => String.t() | nil,
                optional(:event_type) => String.t() | nil
              }
              | {:error, :invalid_payload}

  @doc """
  Optional synchronous handshake hook run after verification and before
  persisting an event. Return `:continue` to store and queue the event, or
  `{:respond, status, headers, body}` to answer immediately.
  """
  @callback handle_challenge(Plug.Conn.t(), binary(), map() | nil) :: challenge_result()

  @callback sensitive_headers() :: [String.t()]

  @optional_callbacks [
    sensitive_headers: 0,
    scope: 0,
    verify: 3,
    extract_metadata: 2,
    handle_challenge: 3
  ]

  defmacro __using__(opts) do
    key = Keyword.fetch!(opts, :key)
    name = Keyword.fetch!(opts, :name)
    description = Keyword.get(opts, :description, "")
    scope = Keyword.get(opts, :scope, :installation)
    verifier = Keyword.get(opts, :verifier, :standard_webhooks)

    sensitive = Keyword.get(opts, :sensitive_headers, [])

    quote do
      @behaviour GoodBase.Webhooks.Inbound.Handler

      @impl GoodBase.Webhooks.Inbound.Handler
      def key, do: unquote(key)

      @impl GoodBase.Webhooks.Inbound.Handler
      def name, do: unquote(name)

      @impl GoodBase.Webhooks.Inbound.Handler
      def description, do: unquote(description)

      @impl GoodBase.Webhooks.Inbound.Handler
      def scope, do: unquote(scope)

      @impl GoodBase.Webhooks.Inbound.Handler
      def verifier, do: unquote(Macro.escape(verifier))

      @impl GoodBase.Webhooks.Inbound.Handler
      def extract_metadata(_conn, _payload), do: %{}

      @impl GoodBase.Webhooks.Inbound.Handler
      def handle_challenge(_conn, _raw_body, _payload), do: :continue

      @impl GoodBase.Webhooks.Inbound.Handler
      def sensitive_headers, do: unquote(sensitive)

      defoverridable sensitive_headers: 0, extract_metadata: 2, handle_challenge: 3
    end
  end

  @doc "All valid handler scopes."
  @spec scopes() :: [scope()]
  def scopes, do: @scopes

  @doc "Returns `handler`'s declared scope, defaulting to `:installation` when omitted."
  @spec scope_of(module()) :: term()
  def scope_of(handler) when is_atom(handler) do
    if function_exported?(handler, :scope, 0), do: handler.scope(), else: :installation
  end

  @doc "Validates a handler `scope/0` declaration."
  @spec normalize_scope(term()) :: {:ok, scope()} | {:error, String.t()}
  def normalize_scope(scope) when scope in @scopes, do: {:ok, scope}

  def normalize_scope(other) do
    {:error, "invalid scope #{inspect(other)}; expected :installation, :account, or :both"}
  end

  @doc "True when `handler` is eligible for `target_scope` (`:installation` or `:account`)."
  @spec allows_scope?(module(), target_scope()) :: boolean()
  def allows_scope?(handler, :installation), do: scope_of(handler) in [:installation, :both]
  def allows_scope?(handler, :account), do: scope_of(handler) in [:account, :both]

  @doc """
  Validates and normalizes a `verifier/0` declaration into
  `{:ok, :configurable}` or `{:ok, {auth_type, auth_config}}` (with
  string-keyed JSON-compatible config), or `{:error, message}`.
  """
  @spec normalize_verifier(term()) ::
          {:ok, :configurable | {atom(), map()}} | {:error, String.t()}
  def normalize_verifier(:standard_webhooks), do: {:ok, {:standard_webhooks, %{}}}
  def normalize_verifier(:bearer), do: {:ok, {:bearer, %{}}}
  def normalize_verifier(:custom), do: {:ok, {:custom, %{}}}
  def normalize_verifier(:configurable), do: {:ok, :configurable}

  def normalize_verifier({:standard_webhooks, opts}) when is_list(opts) do
    with {:ok, config} <- normalize_tolerance(opts, %{}) do
      {:ok, {:standard_webhooks, config}}
    end
  end

  def normalize_verifier({:header_secret, opts}) when is_list(opts) do
    with {:ok, header} <- fetch_header(opts) do
      {:ok, {:header_secret, %{"header" => header}}}
    end
  end

  def normalize_verifier({:hmac_sha256, opts}) when is_list(opts) do
    with {:ok, header} <- fetch_header(opts),
         {:ok, prefix} <- fetch_prefix(opts),
         {:ok, encoding} <- fetch_encoding(opts),
         {:ok, config} <-
           normalize_timestamp_header(opts, %{
             "header" => header,
             "prefix" => prefix,
             "encoding" => encoding
           }) do
      {:ok, {:hmac_sha256, config}}
    end
  end

  def normalize_verifier(other) do
    {:error, "invalid verifier #{inspect(other)}"}
  end

  defp fetch_header(opts) do
    case Keyword.get(opts, :header) do
      header when is_binary(header) ->
        trimmed = header |> String.trim() |> String.downcase()
        if trimmed == "", do: {:error, "verifier :header must be non-empty"}, else: {:ok, trimmed}

      _other ->
        {:error, "verifier requires a string :header option"}
    end
  end

  defp fetch_prefix(opts) do
    case Keyword.get(opts, :prefix, "") do
      prefix when is_binary(prefix) -> {:ok, prefix}
      other -> {:error, "verifier :prefix must be a string, got #{inspect(other)}"}
    end
  end

  defp fetch_encoding(opts) do
    case Keyword.get(opts, :encoding, :hex) do
      :hex -> {:ok, "hex"}
      "hex" -> {:ok, "hex"}
      :base64 -> {:ok, "base64"}
      "base64" -> {:ok, "base64"}
      other -> {:error, "verifier :encoding must be :hex or :base64, got #{inspect(other)}"}
    end
  end

  defp normalize_timestamp_header(opts, config) do
    case Keyword.get(opts, :timestamp_header) do
      nil ->
        {:ok, config}

      header when is_binary(header) ->
        trimmed = header |> String.trim() |> String.downcase()

        if trimmed == "" do
          {:error, "verifier :timestamp_header must be non-empty"}
        else
          normalize_tolerance(opts, Map.put(config, "timestamp_header", trimmed))
        end

      other ->
        {:error, "verifier :timestamp_header must be a string, got #{inspect(other)}"}
    end
  end

  defp normalize_tolerance(opts, config) do
    case Keyword.get(opts, :timestamp_tolerance_seconds) do
      nil ->
        {:ok, config}

      secs when is_integer(secs) and secs > 0 ->
        {:ok, Map.put(config, "timestamp_tolerance_seconds", secs)}

      other ->
        {:error,
         "verifier :timestamp_tolerance_seconds must be a positive integer, got #{inspect(other)}"}
    end
  end
end
