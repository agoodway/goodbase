defmodule GoodBase.Webhooks.Inbound.Catalog do
  @moduledoc """
  Configured inbound webhook handlers followed by capabilities from the immutable plugin catalog.

  Optional apps register named entries under
  `config :goodbase_webhooks, :extra_inbound_handlers` (a keyword list where
  `key: false` removes an entry), which precede user-configured
  `config :goodbase_webhooks, GoodBase.Webhooks.Inbound, handlers: [...]`.

  Config is read on every call so the catalog works where the app is not
  started (migrations, release tasks, tests).

  Handler keys are stored on endpoints and events and are never renamed.
  """

  alias GoodBase.Authorization.Catalog, as: PermissionCatalog
  alias GoodBase.Extensions
  alias GoodBase.ServiceAccounts
  alias GoodBase.Webhooks.Inbound.{Action, ExecutionResolver, Handler}

  @scopes Map.new(Handler.scopes(), &{Atom.to_string(&1), &1})
  @verifiers Map.new(
               ~w(standard_webhooks hmac_sha256 header_secret bearer custom)a,
               &{Atom.to_string(&1), &1}
             )
  @key_format ~r/\A[a-z][a-z0-9_]{0,62}\z/

  @doc "Lists explicit and contributed handler modules in display order."
  @spec handlers() :: [module()]
  def handlers, do: Enum.map(descriptors(), & &1.module)

  defp configured do
    extra_handlers() ++ configured_handlers()
  end

  defp extra_handlers do
    Extensions.entries(:extra_inbound_handlers, :goodbase_webhooks)
  end

  defp configured_handlers do
    :goodbase_webhooks
    |> Application.get_env(GoodBase.Webhooks.Inbound, [])
    |> Keyword.get(:handlers, [])
  end

  @doc "Reads configured handlers eligible for `target_scope` (`:installation` or `:account`)."
  @spec handlers(Handler.target_scope()) :: [module()]
  def handlers(target_scope) when target_scope in [:installation, :account] do
    Enum.map(descriptors_for_scope(target_scope), & &1.module)
  end

  @doc "Lists all receiver descriptors eligible for a scope."
  def descriptors_for_scope(target_scope) do
    Enum.filter(descriptors(), &allows?(&1, target_scope))
  end

  @doc "Returns `{:ok, module}` for `key`, or `:error`."
  @spec fetch(term()) :: {:ok, module()} | :error
  def fetch(key) when is_binary(key) do
    with {:ok, d} <- descriptor(key), do: {:ok, d.module}
  end

  def fetch(_key), do: :error

  @doc """
  Fetches `key` and checks eligibility for `target_scope` (`:installation` or
  `:account`). Returns `{:ok, module}`, `{:error, :unknown}`, or
  `{:error, :ineligible}`.
  """
  @spec fetch_for_scope(term(), Handler.target_scope()) ::
          {:ok, module()} | {:error, :unknown | :ineligible}
  def fetch_for_scope(key, target_scope) when target_scope in [:installation, :account] do
    with {:ok, d} <- descriptor_for_scope(key, target_scope), do: {:ok, d.module}
  end

  @doc "Returns the matching owner and contract for an eligible receiver."
  def descriptor_for_scope(key, target_scope) do
    case descriptor(key) do
      :error ->
        {:error, :unknown}

      {:ok, d} ->
        if allows?(d, target_scope),
          do: {:ok, d},
          else: {:error, :ineligible}
    end
  end

  @doc "True when `key` names a configured handler eligible for `target_scope`."
  @spec eligible?(term(), Handler.target_scope()) :: boolean()
  def eligible?(key, target_scope) when target_scope in [:installation, :account] do
    match?({:ok, _}, fetch_for_scope(key, target_scope))
  end

  @doc "Returns the handler module for `key`, or raises `ArgumentError`."
  @spec fetch!(String.t()) :: module()
  def fetch!(key) do
    case fetch(key) do
      {:ok, handler} -> handler
      :error -> raise ArgumentError, "unknown inbound webhook handler #{inspect(key)}"
    end
  end

  @doc "True when `key` names a configured inbound handler."
  @spec known?(term()) :: boolean()
  def known?(key), do: match?({:ok, _}, fetch(key))

  @doc """
  Validates every configured inbound handler. Raises `ArgumentError` on a
  module that does not implement `GoodBase.Webhooks.Inbound.Handler`, a
  malformed or duplicate key, an invalid `scope/0`, an invalid `verifier/0`,
  or `:custom` without `verify/3`.
  """
  @spec validate!() :: :ok
  def validate! do
    handlers = configured()
    Extensions.unique!(handlers, :inbound_handlers)
    Enum.each(handlers, &validate_handler!/1)
    validate_owners!(published())
  end

  @doc "Rejects ambiguous handler keys and incompatible activation scopes."
  def validate_owners!(candidate) do
    _owners = candidate |> descriptors() |> Enum.reduce(%{}, &register!/2)
    :ok
  end

  defp register!(d, owners) do
    if d.scope == :installation and d.activation in [:account, :managed] do
      raise ArgumentError, "installation handler #{d.key} cannot use #{d.activation} activation"
    end

    if previous = owners[d.key] do
      raise ArgumentError,
            "duplicate inbound webhook handler key #{inspect(d.key)} for #{inspect(previous)} and #{inspect(d.owner)}"
    end

    Map.put(owners, d.key, d.owner)
  end

  @doc "Looks up a handler and its immutable ownership."
  def descriptor(key),
    do: Enum.find_value(descriptors(), :error, fn d -> if d.key == key, do: {:ok, d} end)

  @doc "Lists explicit handlers first, followed by admitted capabilities in dependency order."
  def descriptors(candidate \\ published()) do
    host = Enum.map(configured(), &describe_host/1)

    plugins =
      for id <- candidate.order,
          plugin = candidate.by_id[id],
          {entry, contract} <-
            Enum.zip(plugin.inbound_webhooks, plugin.extensions["inbound_webhooks"]) do
        %{
          module: entry.handler,
          key: contract["key"],
          owner: {:plugin, id, entry.id},
          activation: plugin.activation,
          contract_id: plugin.contract_id,
          scope: Map.fetch!(@scopes, contract["scope"]),
          verifier: verifier_contract(contract),
          sensitive_headers: contract["sensitive_headers"]
        }
      end

    host ++ plugins
  end

  defp verifier_contract(%{"verifier" => "configurable"}), do: :configurable

  defp verifier_contract(contract),
    do: {Map.fetch!(@verifiers, contract["verifier"]), contract["options"]}

  @doc "Reads pinned plugin verification policy or the configured host handler."
  def verifier(%{owner: :host, module: mod}), do: Handler.normalize_verifier(mod.verifier())
  def verifier(%{verifier: verifier}), do: {:ok, verifier}

  defp published do
    case :persistent_term.get(GoodBase.Hooks, nil) do
      %{plugins: plugins} -> plugins
      _ -> %{order: []}
    end
  end

  defp describe_host(mod) do
    %{
      module: mod,
      key: mod.key(),
      owner: :host,
      activation: nil,
      contract_id: nil,
      scope: Handler.scope_of(mod)
    }
  end

  defp allows?(%{activation: mode}, :installation) when mode in [:account, :managed], do: false
  defp allows?(d, scope), do: d.scope in [:both, scope]

  @doc "Checks a configured or contributed handler against the inbound contract."
  def validate_handler!(handler) do
    with true <- is_atom(handler),
         {:module, _} <- Code.ensure_loaded(handler),
         true <- function_exported?(handler, :key, 0),
         true <- function_exported?(handler, :name, 0),
         true <- function_exported?(handler, :description, 0),
         true <- function_exported?(handler, :verifier, 0),
         true <- function_exported?(handler, :handle_event, 1) do
      key = handler.key()
      scope = Handler.scope_of(handler)
      verifier = handler.verifier()
      validate_key!(handler, key)
      validate_name!(handler, handler.name())
      validate_scope!(handler, scope)
      validate_verifier!(handler, verifier)
      if Action.action?(handler), do: validate_action!(handler)
      %{key: key, scope: scope, verifier: verifier, sensitive_headers: sensitive_headers(handler)}
    else
      _ ->
        raise ArgumentError,
              "#{inspect(handler)} is not a GoodBase.Webhooks.Inbound.Handler"
    end
  end

  @doc "Returns normalized header names to exclude from the inbox."
  def sensitive_headers(%{owner: :host, module: mod}), do: sensitive_headers(mod)
  def sensitive_headers(%{sensitive_headers: names}), do: names

  def sensitive_headers(handler) do
    headers =
      if function_exported?(handler, :sensitive_headers, 0),
        do: handler.sensitive_headers(),
        else: []

    unless is_list(headers) and Enum.all?(headers, &(is_binary(&1) and String.trim(&1) != "")) do
      raise ArgumentError, "invalid sensitive headers"
    end

    Enum.map(headers, &(&1 |> String.trim() |> String.downcase()))
  end

  defp validate_action!(handler) do
    fail = fn message ->
      raise ArgumentError,
            "inbound webhook action #{inspect(handler)} (#{inspect(handler.key())}): #{message}"
    end

    unless function_exported?(handler, :schema, 0) and
             function_exported?(handler, :__action_metadata__, 0),
           do: fail.("is not a Jido.Action")

    unless is_binary(handler.description()), do: fail.("needs a Jido description")

    case Action.fields(handler.schema()) do
      {:ok, _fields} -> :ok
      {:error, message} -> fail.(message)
    end

    validate_action_permissions!(handler, fail)
  end

  defp validate_action_permissions!(handler, fail) do
    permissions = handler.__inbound_action__().permissions

    unless is_list(permissions) and Enum.all?(permissions, &is_binary/1),
      do: fail.(":permissions must be a list of strings")

    case Handler.scope_of(handler) do
      :installation ->
        if permissions != [], do: fail.("installation actions take no :permissions")

      _account ->
        validate_account_authority!(permissions, fail)
    end

    :ok
  end

  defp validate_account_authority!(permissions, fail) do
    if permissions == [], do: fail.("account actions need a non-empty :permissions list")

    case permissions -- MapSet.to_list(PermissionCatalog.names()) do
      [] -> :ok
      unknown -> fail.("unknown permissions #{inspect(unknown)}")
    end

    case permissions -- MapSet.to_list(ServiceAccounts.safe_permissions()) do
      [] ->
        :ok

      unsafe ->
        fail.(
          "permissions #{inspect(unsafe)} are not in " <>
            "config :goodbase, GoodBase.ServiceAccounts, safe_permissions: [...]"
        )
    end

    if is_nil(ExecutionResolver.key()),
      do:
        fail.(
          "account actions need #{inspect(ExecutionResolver)} registered under " <>
            "config :goodbase, GoodBase.ServiceAccounts, resolvers: [...]"
        )
  end

  defp validate_scope!(handler, scope) do
    case Handler.normalize_scope(scope) do
      {:ok, _scope} ->
        :ok

      {:error, message} ->
        raise ArgumentError, "inbound webhook handler #{inspect(handler)}: #{message}"
    end
  end

  defp validate_key!(handler, key) do
    unless is_binary(key) and Regex.match?(@key_format, key) do
      raise ArgumentError,
            "inbound webhook handler key #{inspect(key)} must be lowercase letters, " <>
              "digits and _ (#{inspect(handler)})"
    end
  end

  defp validate_name!(handler, name) do
    unless is_binary(name) and String.trim(name) != "" do
      raise ArgumentError,
            "inbound webhook handler #{inspect(handler)} needs a non-empty string name"
    end
  end

  defp validate_verifier!(handler, verifier) do
    case Handler.normalize_verifier(verifier) do
      {:ok, {:custom, _config}} ->
        unless function_exported?(handler, :verify, 3) do
          raise ArgumentError,
                "inbound webhook handler #{inspect(handler)} sets verifier: :custom " <>
                  "but does not export verify/3"
        end

        :ok

      {:ok, _normalized} ->
        :ok

      {:error, message} ->
        raise ArgumentError,
              "inbound webhook handler #{inspect(handler)}: #{message}"
    end
  end
end
