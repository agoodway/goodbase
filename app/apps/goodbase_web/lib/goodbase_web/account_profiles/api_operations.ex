defmodule GoodBaseWeb.AccountProfiles.ApiOperations do
  @moduledoc """
  Account controls use the controller's OpenAPI operationId. Undocumented
  controllers use the same module.action convention. Plugin dispatch has one
  control per read and write endpoint, in addition to plugin entitlements.
  """
  @behaviour GoodBase.AccountProfiles.Operation
  alias GoodBase.AccountProfiles.{Definition, Exposure, Operation, Resolver}
  alias GoodBase.Authorization.Rule
  alias GoodBaseWeb.Api.V1.PluginController
  alias GoodBaseWeb.ApiAccess

  @impl true
  def operations do
    entries()
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq_by(&Operation.key/1)
  end

  @doc "Reachable tenant routes with the rules used to authorize and document them."
  def entries do
    routes = Enum.uniq_by(ApiAccess.keyed_routes(), &{&1.verb, &1.path})

    for r <- routes,
        rule = ApiAccess.rule(r.plug, r.plug_opts),
        classify(rule) in [:account, :cross_account] do
      rule = %{rule | registration: Map.get(r, :plugin_registration, rule.registration)}
      op = descriptor(r.plug, r.plug_opts, rule)
      {%{op | method: String.upcase(to_string(r.verb)), path: r.path}, rule, r.plug, r.plug_opts}
    end
  end

  @doc "Installation and user-only actions do not depend on an account policy."
  def classify(:public), do: :public
  def classify(%Rule{superadmin: true}), do: :operator
  def classify(%Rule{superadmin_login: true}), do: :operator
  def classify(%Rule{user_scoped: true}), do: :user
  def classify(%Rule{cross_account: true}), do: :cross_account
  def classify(%Rule{}), do: :account

  @doc "Read only this action's metadata on the request path."
  def descriptor(controller, action, rule) do
    meta =
      if function_exported?(controller, :open_api_operation, 1),
        do: controller.open_api_operation(action)

    id = (meta && meta.operationId) || "#{inspect(controller)}.#{action}"

    group =
      case Enum.reverse(Module.split(controller)) do
        ["Controller", parent | _] -> parent
        ["Controller"] -> "controller"
        [name | _] -> String.replace_suffix(name, "Controller", "")
      end

    %Operation{
      surface: :api,
      id: id,
      label: (meta && meta.summary) || id,
      group: Macro.underscore(group),
      write: not String.ends_with?(rule.scope, ":read"),
      scopes: [rule.scope]
    }
  end

  @doc "Plugin administration also requires the interactive OAuth credential."
  def credential?(conn, PluginController, action) when action in [:installed, :show, :update],
    do: not is_nil(conn.assigns[:current_oauth_token])

  def credential?(_, _, _), do: true

  @doc "Evaluate one account operation against a single authoritative snapshot."
  def exposed?(op, layers) do
    case Resolver.decide(Definition.operation(op), layers) do
      {:ok, decision} -> Exposure.allowed?(decision, op)
      _ -> false
    end
  end
end
