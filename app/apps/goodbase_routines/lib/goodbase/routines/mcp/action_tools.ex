defmodule GoodBase.Routines.MCP.ActionTools do
  @moduledoc """
  Generic MCP tools for the Jido actions in `GoodBase.Routines.Registry`.

  Nothing here names a specific action. An action's `context` is
  `%{scope: scope}`, the `GoodBase.Accounts.Scope` of the request: pass it to
  context functions, and to `GoodBase.Routines.Runs.start_flow/3`.
  """

  use GoodBase.MCP.Tools

  alias GoodBase.MCP.{Context, Result}
  alias GoodBase.Routines.{Registry, Runs}
  alias Jido.Action.Tool

  access "list_actions", scope: :read, permission: "routines:view"

  tool "list_actions", "List the actions that can be run, with their parameter schemas" do
    annotations(readOnlyHint: true)

    run(fn _args, state ->
      actions =
        for action <- Registry.actions() do
          action |> Tool.to_tool() |> Map.take([:name, :description, :parameters_schema])
        end

      {:ok, Result.ok(%{actions: actions}), state}
    end)
  end

  access "run_action", scope: :write, permission: "routines:run"

  tool "run_action", "Run one action and return its result" do
    param(:action, :string, required: true, description: "Action name from list_actions")
    param(:params, :object, default: %{}, description: "Parameters matching the action schema")

    run(fn %{action: name, params: params}, state ->
      result =
        case Registry.fetch_action(name) do
          {:ok, action} -> execute(action, params)
          :error -> Result.error("Unknown action #{name}. Call list_actions.")
        end

      {:ok, result, state}
    end)
  end

  defp execute(action, params) do
    params = Tool.convert_params_using_schema(params, action.schema())

    case Jido.Exec.run(action, params, Runs.action_context(Context.current().scope)) do
      {:ok, result} -> Result.ok(result)
      {:ok, result, _directives} -> Result.ok(result)
      {:error, error} when is_exception(error) -> Result.error(Exception.message(error))
      {:error, reason} -> Result.error(inspect(reason))
    end
  end
end
