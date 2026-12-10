defmodule GoodBase.MCP.Policy do
  @moduledoc """
  Which OAuth scope and which permission each MCP tool needs.

  `build/1` collects the `access` rules of a `GoodBase.MCP.Server`'s
  components into a tool-to-rule map and validates it. `authorize_scopes/3`
  and `authorize_permissions/3` check a parsed JSON-RPC body against that
  map.

  `mcp:read` and `mcp:write` are independent: write does not imply read.

  Besides tools, a server may declare MCP Apps views: `ui://` resources with
  the `text/html;profile=mcp-app` MIME type (`Arbor.MCP.Apps`). Each needs its
  own `access` rule, keyed by its URI, and `resources/read` of it is checked
  like a tool call. Every other resource, resource templates and prompts are
  refused.

  Agent Skills the endpoint serves (`GoodBase.MCP.skills_dir/0`) need
  `mcp:read` and no permission: `skills/list`, `skills/get`, and
  `resources/read` and `resources/directory/read` of `skill://` URIs.
  """

  alias Arbor.MCP.Apps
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
  @resource_not_found -32_002
  @refused_method_prefixes ["resources/", "prompts/", "tasks/"]

  @channel "mcp"
  @read Rule.scope_name(@channel, :read)
  @write Rule.scope_name(@channel, :write)
  @unsupported [resource_templates: "resource template", prompts: "prompt"]
  @ui_scheme "ui://"
  @skill_scheme "skill://"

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

  @doc "Whether a rule's name is a `ui://` resource URI rather than a tool name."
  @spec ui_resource?(term()) :: boolean()
  def ui_resource?(name), do: is_binary(name) and String.starts_with?(name, @ui_scheme)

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
  matching `audience` (`:account` by default, or `:admin`), plus any
  `extra_components` (`GoodBase.MCP.Tools` modules registered via config).

  Returns an error naming the problem when `server` is not such a module,
  has the wrong audience (`admin: true` on an account server or vice versa),
  an extra component is not a `GoodBase.MCP.Tools` DSL module, two modules
  declare the same tool or view, any module declares a resource template, a
  prompt, or a resource that is not a `ui://` MCP Apps view, `server`
  declares a tool or resource in its own body, a tool or view has no `access`
  rule, an `access` rule names one nobody exposes, a tool links to a view
  nobody declares, mixes superadmin and account rules across audiences, or a
  rule names a permission outside the `GoodBase.Authorization` catalog. Never
  raises.
  """
  @spec build(module(), audience(), [module()]) :: {:ok, rules()} | {:error, String.t()}
  def build(server, audience \\ :account, extra_components \\ [])
      when audience in [:account, :admin] and is_list(extra_components) do
    with :ok <- ensure_server(server, audience),
         extras = Enum.uniq(extra_components) -- server.__goodbase_mcp_components__(),
         :ok <- ensure_components(extras),
         info = merge_components(server, extras),
         :ok <- only_tools(server, info),
         :ok <- only_ui_resources(server, info.resources),
         entries = info.tools ++ info.resources,
         :ok <- no_inline_tools(server, entries),
         :ok <- no_duplicate_entries(entries),
         :ok <- ui_links(info),
         declared = declared_rules(server, extras, entries),
         :ok <- every_tool_ruled(entries, declared),
         :ok <- every_rule_used(entries, declared),
         :ok <- matching_audience_rules(declared, audience),
         :ok <- known_permissions(declared) do
      {:ok, Map.new(declared, fn {_module, tool, rule} -> {tool, rule} end)}
    end
  end

  @doc """
  Checks a parsed JSON-RPC body against the granted OAuth scopes.

  `body` is `conn.body_params`, unwrapped exactly as `Arbor.MCP.HttpPlug`
  unwraps it. A `tools/call` needs its tool's scope, and a `resources/read`
  of a `ui://` view its view's scope, and a skill request `mcp:read`.
  Everything else,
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
    scope =
      case rule_for(rules, request) do
        {_name, %Rule{scope: scope}} -> scope
        nil -> if skill_request?(request), do: @read
      end

    if scope && scope not in granted, do: {:error, [scope]}
  end

  defp skill_request?(%{"method" => method}) when method in ["skills/list", "skills/get"],
    do: true

  defp skill_request?(%{"method" => method, "params" => %{"uri" => uri}})
       when method in ["resources/read", "resources/directory/read"],
       do: skill_uri?(uri)

  defp skill_request?(_request), do: false

  defp skill_uri?(uri), do: is_binary(uri) and String.starts_with?(uri, @skill_scheme)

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
  handler override, has no rule and must not run. A `resources/read` of a URI
  that is neither a declared `ui://` view nor a `skill://` file, and a
  `resources/directory/read` of a non-`skill://` URI, are refused with
  `-32002` "Resource not found: <uri>". `resources/list` passes, and
  `skills/*` reaches the server, which answers `-32601` when it serves no
  skills. Any other method under
  `resources/`, `prompts/` or `tasks/` is refused with `-32601` "Method not
  found: <method>". A malformed request (no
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
    unless Map.has_key?(rules, name) and not ui_resource?(name) do
      %{id: Map.get(request, "id"), code: @invalid_params, message: "Unknown tool: #{name}"}
    end
  end

  defp method_refusal(
         rules,
         %{"method" => "resources/read", "params" => %{"uri" => uri}} = request
       )
       when is_binary(uri) do
    unless skill_uri?(uri) or (ui_resource?(uri) and Map.has_key?(rules, uri)) do
      %{
        id: Map.get(request, "id"),
        code: @resource_not_found,
        message: "Resource not found: #{uri}"
      }
    end
  end

  defp method_refusal(
         _rules,
         %{"method" => "resources/directory/read", "params" => %{"uri" => uri}} = request
       )
       when is_binary(uri) do
    unless skill_uri?(uri) do
      %{
        id: Map.get(request, "id"),
        code: @resource_not_found,
        message: "Resource not found: #{uri}"
      }
    end
  end

  defp method_refusal(_rules, %{"method" => "resources/list"}), do: nil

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
    if ui_resource?(name), do: nil, else: fetch_rule(rules, name)
  end

  defp rule_for(rules, %{"method" => "resources/read", "params" => %{"uri" => uri}})
       when is_binary(uri) do
    if ui_resource?(uri), do: fetch_rule(rules, uri)
  end

  defp rule_for(_rules, _body), do: nil

  defp fetch_rule(rules, name) do
    case Map.fetch(rules, name) do
      {:ok, rule} -> {name, rule}
      :error -> nil
    end
  end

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

  defp ensure_components(modules) do
    Enum.reduce_while(modules, :ok, fn module, :ok ->
      if is_atom(module) and Code.ensure_loaded?(module) and
           function_exported?(module, :__mcp_dsl_component__, 0) and
           not function_exported?(module, :__goodbase_mcp_server__, 0) do
        {:cont, :ok}
      else
        {:halt,
         {:error, "#{inspect(module)} is not a component module that uses GoodBase.MCP.Tools"}}
      end
    end)
  end

  defp merge_components(server, extras) do
    Enum.reduce(extras, server.__mcp_dsl_component__(), fn component, acc ->
      extra = component.__mcp_dsl_component__()

      %{
        acc
        | tools: acc.tools ++ extra.tools,
          resources: acc.resources ++ extra.resources,
          resource_templates: acc.resource_templates ++ extra.resource_templates,
          prompts: acc.prompts ++ extra.prompts
      }
    end)
  end

  defp no_duplicate_entries(entries) do
    entries
    |> Enum.group_by(& &1.id)
    |> Enum.find_value(:ok, fn
      {_id, [_single]} ->
        nil

      {id, duplicates} ->
        modules = Enum.map_join(duplicates, ", ", &inspect(&1.module))
        {:error, "duplicate #{kind(id)} #{inspect(id)} declared by #{modules}"}
    end)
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

  defp only_ui_resources(server, resources) do
    mime_type = Apps.mime_type()

    case Enum.find(resources, &(not ui_resource?(&1.id) or mime_of(&1) != mime_type)) do
      nil ->
        :ok

      entry ->
        {:error,
         "#{inspect(server)} declares the resource #{inspect(entry.id)} " <>
           "(from #{inspect(entry.module)}); only ui:// MCP Apps views with " <>
           "mime_type #{inspect(mime_type)} are supported"}
    end
  end

  defp mime_of(%{definition: definition}), do: definition[:mimeType] || definition["mimeType"]

  # Every tool's _meta.ui.resourceUri names a declared view, and its UI
  # metadata is well formed (Arbor.MCP.Apps.validate_catalog/2).
  defp ui_links(info) do
    tools = Enum.map(info.tools, &string_keys(&1.definition))
    resources = Enum.map(info.resources, &string_keys(&1.definition))

    case Apps.validate_catalog(tools, resources) do
      :ok ->
        :ok

      {:error, {:missing_ui_resource, uri}} ->
        {:error, "a tool links to the view #{inspect(uri)}, which no component declares"}

      {:error, {:invalid_app_field, field}} ->
        {:error, "a tool's _meta.ui has an invalid #{field}"}
    end
  end

  defp string_keys(map), do: map |> Jason.encode!() |> Jason.decode!()

  defp no_inline_tools(server, entries) do
    case Enum.find(entries, &(&1.module == server)) do
      nil ->
        :ok

      entry ->
        {:error,
         "#{kind(entry.id)} #{inspect(entry.id)} is declared in the server module " <>
           "#{inspect(server)}; declare it in a component module that uses GoodBase.MCP.Tools"}
    end
  end

  defp kind(name), do: if(ui_resource?(name), do: "resource", else: "tool")

  # {owning module, tool name, rule} for every access rule of the server's
  # components, extra configured components, and every module that owns one of its tools.
  defp declared_rules(server, extras, tools) do
    modules =
      Enum.uniq(server.__goodbase_mcp_components__() ++ extras ++ Enum.map(tools, & &1.module))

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
         "#{kind(entry.id)} #{inspect(entry.id)} in #{inspect(entry.module)} has no access rule; " <>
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
         "the access rule for #{inspect(tool)} in #{inspect(module)} names no tool or view that module declares"}
    end
  end

  defp known_permissions(declared) do
    case Enum.find(declared, fn {_module, _tool, rule} -> Rule.unknown_permission?(rule) end) do
      nil ->
        :ok

      {module, tool, %Rule{permission: permission}} ->
        {:error,
         "#{kind(tool)} #{inspect(tool)} in #{inspect(module)} needs permission #{inspect(permission)}, " <>
           "which is not in the GoodBase.Authorization catalog"}
    end
  end
end
