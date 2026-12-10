defmodule GoodBase.MCP.Policy do
  @moduledoc """
  Which OAuth scope and which permission each MCP tool needs.

  `build/1` collects the `access` rules of a `GoodBase.MCP.Server`'s
  components into a tool-to-rule map and validates it. `authorize_scopes/3`
  and `authorize_permissions/3` check a parsed JSON-RPC body against that
  map.

  `mcp:read` and `mcp:write` are independent: write does not imply read.
  """

  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization.Rule
  alias GoodBase.MCP.Context

  @type audience :: :account | :admin
  @type rules :: %{String.t() => Rule.t()}
  @type refusal :: %{id: term(), tool: String.t(), permission: String.t() | nil}
  @type rpc_refusal :: %{id: term(), code: integer(), message: String.t()}

  # JSON-RPC error codes.
  @invalid_params -32_602
  @method_not_found -32_601
  @refused_method_prefixes ["resources/", "prompts/", "tasks/"]

  @channel "mcp"
  @read Rule.scope_name(@channel, :read)
  @write Rule.scope_name(@channel, :write)
  @unsupported [resource_templates: "resource template", resources: "resource", prompts: "prompt"]

  @rules_key {__MODULE__, :rules}
  @admin_rules_key {__MODULE__, :admin_rules}

  @doc """
  Returns what `GoodBase.MCP.Supervisor` validated and stored at start for
  the running server of `audience` (`:account` by default, or `:admin`).
  Raises before it has started, rather than judge every request against an
  empty map.
  """
  @spec rules(audience()) :: rules()
  def rules(audience \\ :account) when audience in [:account, :admin] do
    case :persistent_term.get(rules_key(audience), nil) do
      rules when is_map(rules) ->
        rules

      nil ->
        raise "no MCP #{audience} access rules are stored: GoodBase.MCP.Supervisor has not started " <>
                "(is `config :goodbase, GoodBase.MCP, enabled:` false or `admin_server:` unset?)"
    end
  end

  @doc "Stores `rules` as the running server's rules for `audience` (`:account` or `:admin`)."
  @spec store(rules(), audience()) :: :ok
  def store(rules, audience \\ :account)
      when is_map(rules) and audience in [:account, :admin] do
    :persistent_term.put(rules_key(audience), rules)
  end

  @doc "Clears stored rules for `audience`."
  @spec clear(audience()) :: :ok
  def clear(audience) when audience in [:account, :admin] do
    :persistent_term.erase(rules_key(audience))
    :ok
  end

  defp rules_key(:account), do: @rules_key
  defp rules_key(:admin), do: @admin_rules_key

  @doc "Every MCP OAuth scope."
  @spec scopes() :: [String.t()]
  def scopes, do: [@read, @write]

  @doc "The MCP scopes in a token's space-delimited scope string."
  @spec granted(String.t() | nil) :: [String.t()]
  def granted(scope) when is_binary(scope) do
    scope |> String.split(" ", trim: true) |> Enum.filter(&(&1 in scopes())) |> Enum.uniq()
  end

  def granted(_scope), do: []

  @doc """
  Builds the tool-to-rule map for `server`, a `GoodBase.MCP.Server` module
  matching `audience` (`:account` by default, or `:admin`).

  Returns an error naming the problem when `server` is not such a module,
  has the wrong audience (`admin: true` on an account server or vice versa),
  declares a resource, resource template or prompt, declares a tool in its
  own body, exposes a tool with no `access` rule, has an `access` rule for a
  tool it does not expose, mixes superadmin and account rules across
  audiences, or names a permission outside the `GoodBase.Authorization`
  catalog. Never raises.
  """
  @spec build(module(), audience()) :: {:ok, rules()} | {:error, String.t()}
  def build(server, audience \\ :account) when audience in [:account, :admin] do
    with :ok <- ensure_server(server, audience),
         info = server.__mcp_dsl_component__(),
         :ok <- only_tools(server, info),
         :ok <- no_inline_tools(server, info.tools),
         declared = declared_rules(server, info.tools),
         :ok <- every_tool_ruled(info.tools, declared),
         :ok <- every_rule_used(info.tools, declared),
         :ok <- matching_audience_rules(declared, audience),
         :ok <- known_permissions(declared) do
      {:ok, Map.new(declared, fn {_module, tool, rule} -> {tool, rule} end)}
    end
  end

  @doc """
  Checks a parsed JSON-RPC body against the granted OAuth scopes.

  `body` is `conn.body_params`, unwrapped exactly as `Arbor.MCP.HttpPlug`
  unwraps it. A `tools/call` needs its tool's scope. Everything else,
  including a malformed body, needs any one MCP scope (a call to a tool with
  no rule is refused by `authorize_methods/2`). A batch needs every member allowed. Returns the missing
  scopes otherwise.
  """
  @spec authorize_scopes(rules(), term(), [String.t()]) :: :ok | {:error, [String.t()]}
  def authorize_scopes(_rules, _body, []), do: {:error, scopes()}

  def authorize_scopes(rules, body, granted) do
    body
    |> requests()
    |> Enum.find_value(:ok, &missing_scope(rules, &1, granted))
  end

  defp missing_scope(rules, request, granted) do
    case rule_for(rules, request) do
      {_name, %Rule{scope: scope}} -> if scope not in granted, do: {:error, [scope]}
      nil -> nil
    end
  end

  @doc """
  Checks the permission of every `tools/call` in a parsed JSON-RPC body,
  single or batched, against an account scope.

  A tool whose rule has `permission: nil`, a call to an unknown tool and a
  malformed body are allowed. Returns one refusal per call whose permission
  the scope does not hold, with the request id.
  """
  @spec authorize_permissions(rules(), term(), Scope.t()) :: :ok | {:error, [refusal()]}
  def authorize_permissions(rules, body, %Scope{} = scope) do
    refusals =
      for request <- requests(body),
          {name, %Rule{permission: permission} = rule} <- [rule_for(rules, request)],
          not Rule.permitted?(rule, scope) do
        %{id: Map.get(request, "id"), tool: name, permission: permission}
      end

    if refusals == [], do: :ok, else: {:error, refusals}
  end

  @doc """
  Whether a request acting for `context` may call the tool named `name`: the
  tool has a rule, the token was granted its scope, and the member holds its
  permission. `tools/list` lists only these tools.
  """
  @spec callable?(rules(), String.t(), Context.t()) :: boolean()
  def callable?(rules, name, %Context{scope: scope, oauth_scopes: granted}) do
    case Map.fetch(rules, name) do
      {:ok, %Rule{scope: needed} = rule} -> needed in granted and Rule.permitted?(rule, scope)
      :error -> false
    end
  end

  @doc """
  Refuses what the rules do not cover, before it reaches the server.

  A `tools/call` whose `params.name` is a string with no rule is refused with
  JSON-RPC `-32602` "Unknown tool: <name>": a tool added at runtime, or by a
  handler override, has no rule and must not run. Any method under
  `resources/`, `prompts/` or `tasks/` is refused with `-32601` "Method not
  found: <method>": only tools are supported. A malformed request (no
  `params`, a non-string name, a non-object member) is allowed through, for
  the server to answer with its own error. Returns one refusal per refused
  request, with its id.
  """
  @spec authorize_methods(rules(), term()) :: :ok | {:error, [rpc_refusal()]}
  def authorize_methods(rules, body) do
    refusals =
      for request <- requests(body),
          refusal = method_refusal(rules, request),
          refusal != nil,
          do: refusal

    if refusals == [], do: :ok, else: {:error, refusals}
  end

  defp method_refusal(rules, %{"method" => "tools/call", "params" => %{"name" => name}} = request)
       when is_binary(name) do
    unless Map.has_key?(rules, name) do
      %{id: Map.get(request, "id"), code: @invalid_params, message: "Unknown tool: #{name}"}
    end
  end

  defp method_refusal(_rules, %{"method" => method} = request) when is_binary(method) do
    if String.starts_with?(method, @refused_method_prefixes) do
      %{
        id: Map.get(request, "id"),
        code: @method_not_found,
        message: "Method not found: #{method}"
      }
    end
  end

  defp method_refusal(_rules, _request), do: nil

  @doc """
  What `Arbor.MCP.HttpPlug` dispatches for a parsed JSON body (`conn.body_params`):
  `{:batch, members}` for a JSON-RPC batch, `{:single, request}` otherwise.
  The authorizers in this module unwrap the body the same way.
  """
  @spec unwrap(term()) :: {:single, term()} | {:batch, list()}
  # Arbor unwraps "_json" (Plug.Parsers' key for a JSON array) only when it
  # is the one key, and re-encodes the value whatever its type (http_plug.ex,
  # parsed_json_body/2); any other map is one request. A list is a batch of
  # its top-level members; a nested list is an invalid member and is not
  # dispatched (runtime/http_gateway.ex, accept/4 and dispatch/4).
  def unwrap(%{"_json" => batch} = body) when map_size(body) == 1 and is_list(batch),
    do: {:batch, batch}

  def unwrap(%{"_json" => request} = body) when map_size(body) == 1, do: {:single, request}
  def unwrap(body), do: {:single, body}

  # The JSON-RPC requests Arbor dispatches for these body_params.
  defp requests(body) do
    case unwrap(body) do
      {:batch, members} -> members
      {:single, request} -> [request]
    end
  end

  defp rule_for(rules, %{"method" => "tools/call", "params" => %{"name" => name}})
       when is_binary(name) do
    case Map.fetch(rules, name) do
      {:ok, rule} -> {name, rule}
      :error -> nil
    end
  end

  defp rule_for(_rules, _body), do: nil

  defp ensure_server(server, audience) do
    cond do
      not (is_atom(server) and Code.ensure_loaded?(server) and
               function_exported?(server, :__goodbase_mcp_server__, 0)) ->
        {:error, "#{inspect(server)} is not a module that uses GoodBase.MCP.Server"}

      server.__goodbase_mcp_audience__() != audience ->
        expected =
          if audience == :admin, do: "admin: true", else: "admin: false (an account server)"

        {:error,
         "#{inspect(server)} is an #{server.__goodbase_mcp_audience__()} MCP server; " <>
           "expected #{expected}"}

      true ->
        :ok
    end
  end

  defp only_tools(server, info) do
    Enum.find_value(@unsupported, :ok, fn {kind, label} ->
      case Map.get(info, kind, []) do
        [] ->
          nil

        [entry | _] ->
          {:error,
           "#{inspect(server)} declares the #{label} #{inspect(entry.id)} " <>
             "(from #{inspect(entry.module)}); only tools are supported"}
      end
    end)
  end

  defp no_inline_tools(server, tools) do
    case Enum.find(tools, &(&1.module == server)) do
      nil ->
        :ok

      entry ->
        {:error,
         "tool #{inspect(entry.id)} is declared in the server module #{inspect(server)}; " <>
           "declare it in a component module that uses GoodBase.MCP.Tools"}
    end
  end

  # {owning module, tool name, rule} for every access rule of the server's
  # components and of every module that owns one of its tools.
  defp declared_rules(server, tools) do
    modules = Enum.uniq(server.__goodbase_mcp_components__() ++ Enum.map(tools, & &1.module))

    for module <- modules,
        Code.ensure_loaded?(module),
        function_exported?(module, :__mcp_access__, 0),
        {tool, scope, permission, superadmin} <- module.__mcp_access__() do
      {module, tool, Rule.new(@channel, scope, permission, superadmin: superadmin)}
    end
  end

  defp matching_audience_rules(declared, :account) do
    case Enum.find(declared, fn {_module, _tool, rule} -> rule.superadmin end) do
      nil ->
        :ok

      {module, tool, _rule} ->
        {:error,
         "tool #{inspect(tool)} in #{inspect(module)} declares superadmin: true, " <>
           "which belongs on an admin MCP server (`admin: true`), not an account server"}
    end
  end

  defp matching_audience_rules(declared, :admin) do
    case Enum.find(declared, fn {_module, _tool, rule} -> not rule.superadmin end) do
      nil ->
        :ok

      {module, tool, _rule} ->
        {:error,
         "tool #{inspect(tool)} in #{inspect(module)} is on an admin MCP server " <>
           "and must declare superadmin: true"}
    end
  end

  defp every_tool_ruled(tools, declared) do
    ruled = MapSet.new(declared, fn {module, tool, _rule} -> {module, tool} end)

    case Enum.find(tools, &(not MapSet.member?(ruled, {&1.module, &1.id}))) do
      nil ->
        :ok

      entry ->
        {:error,
         "tool #{inspect(entry.id)} in #{inspect(entry.module)} has no access rule; " <>
           ~s|add access #{inspect(entry.id)}, scope: ..., permission: ...|}
    end
  end

  defp every_rule_used(tools, declared) do
    exposed = MapSet.new(tools, &{&1.module, &1.id})

    case Enum.find(declared, fn {module, tool, _rule} ->
           not MapSet.member?(exposed, {module, tool})
         end) do
      nil ->
        :ok

      {module, tool, _rule} ->
        {:error,
         "the access rule for #{inspect(tool)} in #{inspect(module)} names no tool that module declares"}
    end
  end

  defp known_permissions(declared) do
    case Enum.find(declared, fn {_module, _tool, rule} -> Rule.unknown_permission?(rule) end) do
      nil ->
        :ok

      {module, tool, %Rule{permission: permission}} ->
        {:error,
         "tool #{inspect(tool)} in #{inspect(module)} needs permission #{inspect(permission)}, " <>
           "which is not in the GoodBase.Authorization catalog"}
    end
  end
end
