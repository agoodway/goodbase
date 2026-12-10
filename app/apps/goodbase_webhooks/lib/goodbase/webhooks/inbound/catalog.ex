defmodule GoodBase.Webhooks.Inbound.Catalog do
  @moduledoc """
  The inbound webhook handler catalog: the `GoodBase.Webhooks.Inbound.Handler`
  modules listed in `config :goodbase_webhooks, GoodBase.Webhooks.Inbound, handlers: [...]`.

  Config is read on every call so the catalog works where the app is not
  started (migrations, release tasks, tests).

  Handler keys are stored on endpoints and events and are never renamed.
  """

  alias GoodBase.Webhooks.Inbound.Handler

  @key_format ~r/\A[a-z][a-z0-9_]{0,62}\z/

  @doc "Reads `handlers:` from `:goodbase_webhooks` config in display order."
  @spec handlers() :: [module()]
  def handlers do
    :goodbase_webhooks
    |> Application.get_env(GoodBase.Webhooks.Inbound, [])
    |> Keyword.get(:handlers, [])
  end

  @doc "Reads configured handlers eligible for `target_scope` (`:installation` or `:account`)."
  @spec handlers(Handler.target_scope()) :: [module()]
  def handlers(target_scope) when target_scope in [:installation, :account] do
    Enum.filter(handlers(), &Handler.allows_scope?(&1, target_scope))
  end

  @doc "Returns `{:ok, module}` for `key`, or `:error`."
  @spec fetch(term()) :: {:ok, module()} | :error
  def fetch(key) when is_binary(key) do
    case Enum.find(handlers(), &(&1.key() == key)) do
      nil -> :error
      handler -> {:ok, handler}
    end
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
    case fetch(key) do
      :error ->
        {:error, :unknown}

      {:ok, handler} ->
        if Handler.allows_scope?(handler, target_scope),
          do: {:ok, handler},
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
    keys =
      Enum.map(handlers(), fn handler ->
        validate_handler!(handler)
        handler.key()
      end)

    case keys -- Enum.uniq(keys) do
      [] -> :ok
      [dup | _] -> raise ArgumentError, "duplicate inbound webhook handler key #{inspect(dup)}"
    end
  end

  defp validate_handler!(handler) do
    with true <- is_atom(handler),
         {:module, _} <- Code.ensure_loaded(handler),
         true <- function_exported?(handler, :key, 0),
         true <- function_exported?(handler, :name, 0),
         true <- function_exported?(handler, :description, 0),
         true <- function_exported?(handler, :verifier, 0),
         true <- function_exported?(handler, :handle_event, 1) do
      validate_key!(handler, handler.key())
      validate_name!(handler, handler.name())
      validate_scope!(handler, Handler.scope_of(handler))
      validate_verifier!(handler, handler.verifier())
    else
      _ ->
        raise ArgumentError,
              "#{inspect(handler)} is not a GoodBase.Webhooks.Inbound.Handler"
    end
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
