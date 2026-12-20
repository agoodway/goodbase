defmodule GoodBase.Search.Tasks.Support do
  @moduledoc "Shared setup for the `mix goodbase.search.*` tasks."
  alias GoodBase.Search.Indexing.Target
  alias GoodBase.Search.{Maintenance, Operations}

  @doc "Starts the application so tasks use the configured repo."
  def start! do
    Mix.Task.run("app.start")
  end

  @doc "Finds a registered indexed resource or collection by key."
  def target!(key) do
    Enum.find(Target.registered(), &(&1.key == key)) ||
      Mix.raise("no registered indexed resource or collection named #{inspect(key)}")
  end

  @doc "Runs an operation for a named target or every registered target."
  def run(action, args, switches) do
    {opts, keys, invalid} = OptionParser.parse(args, strict: switches)

    if invalid != [] or length(keys) > 1 or (keys == [] and action == :prune),
      do: Mix.raise("invalid arguments for search.#{action}")

    start!()

    targets =
      case keys do
        [] -> Target.registered()
        [key] -> [target!(key)]
      end

    if action == :status, do: print({:ok, Operations.vectors()})

    for target <- targets, do: execute(action, target, opts)
  end

  defp execute(action, target, opts) do
    case action do
      :status -> print({:ok, Maintenance.status(target.module, opts)})
      :prune -> print(Operations.prune(target.module, opts))
      _ -> print(apply(Maintenance, action, [target.module, opts]))
    end
  end

  @doc "Validates a model command before starting the application."
  def model(action, args, switches) do
    case OptionParser.parse(args, strict: switches) do
      {opts, [id], []} ->
        start!()
        print(Operations.model(action, id, opts))

      _ ->
        Mix.raise("expected one model ID and valid options")
    end
  end

  @doc "Prints structured output or exits with a safe error."
  def print({:ok, result}), do: Mix.shell().info(inspect(result, pretty: true, limit: :infinity))
  def print({:error, reason}) when is_atom(reason), do: Mix.raise("search failed: #{reason}")
  def print({:error, _}), do: Mix.raise("search failed")
end
