defmodule GoodBase.Auth.Catalog do
  @moduledoc """
  The catalog of pluggable login methods (`GoodBase.Auth.LoginMethod`).

  Combines optional-app methods listed in `config :goodbase, :extra_auth_methods`
  (keyword map, so optional apps and user config merge without clobbering each
  other) with user-app methods in `config :goodbase, GoodBase.Auth, methods: [...]`.
  """

  alias GoodBase.CatalogContributions

  @key_format ~r/\A[a-z][a-z0-9_]{0,31}\z/
  @reserved_keys ~w(magic_link password registration require_email_confirmation)

  @doc "Registered pluggable login method modules in display order."
  @spec methods() :: [module()]
  def methods, do: legacy_methods() ++ CatalogContributions.entries("auth.methods")

  defp legacy_methods, do: extra_methods() ++ configured_methods()

  @doc "Looks up a registered login method module by `key`."
  @spec fetch(term()) :: {:ok, module()} | :error
  def fetch(key) when is_binary(key) do
    case Enum.find(methods(), &(&1.key() == key)) do
      nil -> :error
      method -> {:ok, method}
    end
  end

  def fetch(_key), do: :error

  @doc "The `GoodBase.Settings` key for a pluggable login method's enable toggle."
  @spec setting_key(String.t() | module()) :: String.t()
  def setting_key(key) when is_binary(key), do: "auth:method_#{key}_enabled"
  def setting_key(method) when is_atom(method), do: setting_key(method.key())

  @doc """
  Validates all registered pluggable login methods.

  Raises `ArgumentError` on a non-method module, malformed, reserved, or
  duplicate key, or a method that provides neither `login_path/0` nor
  `component/0`.
  """
  @spec validate!() :: :ok
  def validate! do
    CatalogContributions.validate!("auth.methods", legacy_methods())

    keys =
      for method <- methods() do
        validate_method!(method)
      end

    case keys -- Enum.uniq(keys) do
      [] -> :ok
      [dup | _] -> raise ArgumentError, "duplicate login method key #{inspect(dup)}"
    end
  end

  defp extra_methods do
    :goodbase
    |> Application.get_env(:extra_auth_methods, [])
    |> Keyword.values()
    |> Enum.reject(&(&1 in [nil, false]))
    |> Enum.flat_map(&List.wrap/1)
  end

  defp configured_methods do
    :goodbase
    |> Application.get_env(GoodBase.Auth, [])
    |> Keyword.get(:methods, [])
  end

  defp validate_method!(method) do
    validate_module!(method)
    key = validate_key!(method)
    validate_label!(method)
    validate_renderer!(method)
    key
  end

  defp validate_module!(method) do
    unless is_atom(method) and match?({:module, _}, Code.ensure_loaded(method)) and
             function_exported?(method, :key, 0) and function_exported?(method, :label, 0) do
      raise ArgumentError, "#{inspect(method)} is not a GoodBase.Auth.LoginMethod"
    end
  end

  defp validate_key!(method) do
    key = method.key()

    unless is_binary(key) and Regex.match?(@key_format, key) do
      raise ArgumentError,
            "login method key #{inspect(key)} must be 1 to 32 lowercase letters, " <>
              "digits, or _ starting with a letter (#{inspect(method)})"
    end

    if key in @reserved_keys do
      raise ArgumentError,
            "login method key #{inspect(key)} is reserved (#{inspect(method)})"
    end

    key
  end

  defp validate_label!(method) do
    label = method.label()

    unless is_binary(label) and String.trim(label) != "" do
      raise ArgumentError,
            "login method #{inspect(method)} must return a non-empty label string"
    end
  end

  defp validate_renderer!(method) do
    login_path = call_optional(method, :login_path, nil)
    component = call_optional(method, :component, nil)

    valid_path? = is_binary(login_path) and String.starts_with?(login_path, "/")
    valid_component? = match?({mod, fun} when is_atom(mod) and is_atom(fun), component)

    if login_path != nil and not valid_path? do
      raise ArgumentError,
            "login method #{inspect(method)} login_path/0 must be a relative path starting with \"/\""
    end

    if component != nil and not valid_component? do
      raise ArgumentError,
            "login method #{inspect(method)} component/0 must be a {module, function} tuple"
    end

    unless valid_path? or valid_component? do
      raise ArgumentError,
            "login method #{inspect(method)} must implement login_path/0 or component/0"
    end
  end

  @doc false
  @spec call_optional(module(), atom(), term()) :: term()
  def call_optional(method, fun, default) do
    if function_exported?(method, fun, 0), do: apply(method, fun, []), else: default
  end
end
