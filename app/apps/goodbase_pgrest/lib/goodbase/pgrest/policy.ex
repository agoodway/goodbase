defmodule GoodBase.PgRest.Policy do
  @moduledoc """
  Startup validation that every permission named by registered PgRest resources,
  declared functions, and `:function_permissions` exists in
  `GoodBase.Authorization.Catalog`.
  """

  alias GoodBase.Authorization.Rule
  alias GoodBase.PgRest.Config

  @doc """
  Checks all configured resources, declared functions, and introspected function
  permission rules against `GoodBase.Authorization.Catalog`.

  Returns `:ok` or `{:error, message}` naming the first unknown permission.
  """
  @spec validate() :: :ok | {:error, String.t()}
  def validate do
    validate(
      resources: Config.resource_modules(),
      functions: Config.function_modules(),
      function_permissions: Config.function_permissions()
    )
  end

  @doc """
  Same as `validate/0`, accepting explicit `:resources`, `:functions`, and
  `:function_permissions` lists for testing.
  """
  @spec validate(keyword()) :: :ok | {:error, String.t()}
  def validate(opts) when is_list(opts) do
    resources = Keyword.get(opts, :resources, [])
    functions = Keyword.get(opts, :functions, [])
    fn_perms = Keyword.get(opts, :function_permissions, %{})

    with :ok <- check_resources(resources),
         :ok <- check_functions(functions) do
      check_function_permissions(fn_perms)
    end
  end

  @doc "`validate/0`, raising `ArgumentError` on a problem."
  @spec validate!() :: :ok
  def validate! do
    case validate() do
      :ok -> :ok
      {:error, message} -> raise ArgumentError, message
    end
  end

  @doc "`validate/1`, raising `ArgumentError` on a problem."
  @spec validate!(keyword()) :: :ok
  def validate!(opts) do
    case validate(opts) do
      :ok -> :ok
      {:error, message} -> raise ArgumentError, message
    end
  end

  defp check_resources(resources) do
    Enum.find_value(resources, :ok, &check_resource/1)
  end

  defp check_resource(resource) do
    if Code.ensure_loaded?(resource) and function_exported?(resource, :__goodbase_pgrest__, 0) do
      Enum.find_value(
        resource.__goodbase_pgrest__().permissions,
        &check_resource_permission(resource, &1)
      )
    end
  end

  defp check_resource_permission(resource, {op, permission}) do
    rule = Rule.new("api", :read, permission)

    if Rule.unknown_permission?(rule) do
      {:error,
       "#{inspect(resource)} operation #{inspect(op)} needs permission #{inspect(permission)}, " <>
         "which is not in the GoodBase.Authorization catalog"}
    end
  end

  defp check_functions(functions) do
    Enum.find_value(functions, :ok, &check_function/1)
  end

  defp check_function(function_mod) do
    if Code.ensure_loaded?(function_mod) and
         function_exported?(function_mod, :__goodbase_pgrest_rule__, 0) do
      rule = function_mod.__goodbase_pgrest_rule__()

      if Rule.unknown_permission?(rule) do
        {:error,
         "#{inspect(function_mod)} needs permission #{inspect(rule.permission)}, " <>
           "which is not in the GoodBase.Authorization catalog"}
      end
    end
  end

  defp check_function_permissions(fn_perms) do
    Enum.find_value(fn_perms, :ok, fn {key, %Rule{} = rule} ->
      if Rule.unknown_permission?(rule) do
        {:error,
         "function_permissions #{inspect(key)} needs permission #{inspect(rule.permission)}, " <>
           "which is not in the GoodBase.Authorization catalog"}
      end
    end)
  end
end
