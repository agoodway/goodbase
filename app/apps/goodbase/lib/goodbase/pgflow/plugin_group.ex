defmodule GoodBase.PgFlow.PluginGroup do
  @moduledoc """
  Package-owned PgFlow inventory, resolved once before workload selection.

  In a job, use `use GoodBase.PgFlow.PluginGroup` and capture
  `&__MODULE__.execute_authorized/2` in the existing perform block. For a flow
  pass `steps: [:load, :save]` and capture `&__MODULE__.execute_authorized_load/2`
  and `&__MODULE__.execute_authorized_save/2` in the corresponding steps.
  Implement private `execute/3` with step (:job for jobs), input and context.

  Account handlers must also export `authority(step, input, context)`. Resolve
  the persisted work item and return `{scope, permission, queued_generation}`
  from authoritative data. Never trust caller-supplied account or permission
  fields. A missing or replaced generation fails closed. Installation handlers
  require an active host installation and never fall back from account scope.

  Dynamic consumers start via `GoodBase.PgFlow.start_plugin_worker/3`.
  """

  alias GoodBase.{Authorization, Plugins, Repo}
  alias GoodBase.Hooks.Schema
  alias GoodBase.Plugins.{ActivationCatalog, Manifest, Registration, Store}
  alias PgFlow.Flow.Definition

  @type entry :: {module(), keyword()}
  @doc "Enumerates static jobs and flows and every permitted dynamic worker."
  @callback definitions() :: %{jobs: [entry()], flows: [entry()], dynamic: [entry()]}

  defmacro __using__(opts) do
    handlers =
      for step <- Keyword.get(opts, :steps, [:job]), into: %{} do
        {step, if(step == :job, do: :execute_authorized, else: :"execute_authorized_#{step}")}
      end

    quote do
      @doc "Lists the generated authorization adapters by step."
      def __authorized_steps__, do: unquote(Macro.escape(handlers))

      unquote_splicing(
        for {step, name} <- handlers do
          quote do
            @doc "Revalidates the current deployment and scope on every PgFlow attempt."
            def unquote(name)(input, context) do
              unquote(__MODULE__).run!(__MODULE__, unquote(step), input, context, fn ->
                execute(unquote(step), input, context)
              end)
            end
          end
        end
      )
    end
  end

  @doc "Checks the group callback before runtime discovery."
  @spec validate!(Registration.t()) :: :ok
  def validate!(%{kind: :pgflow_group, options: %{module: module}}),
    do: GoodBase.DomainExtensions.validate!([module], __MODULE__)

  @doc "Resolves owned, checked modules without enumerating workers at execution time."
  @spec resolve!(Plugins.Catalog.t()) :: [map()]
  def resolve!(catalog) do
    rows = Registration.list(catalog, :pgflow_group)
    Manifest.unique!(Enum.map(rows, & &1.options.module), "pgflow_group")
    entries = Enum.flat_map(rows, &entries!(&1, catalog.by_id[&1.plugin_id]))
    Manifest.unique!(Enum.map(entries, & &1.module), "pgflow_group.module")
    entries
  end

  defp entries!(row, plugin) do
    definitions = row.options.module.definitions()
    kinds = [:dynamic, :flows, :jobs]

    Manifest.validate!(
      is_map(definitions) and Enum.sort(Map.keys(definitions)) == kinds,
      "pgflow_group.definitions"
    )

    for kind <- kinds, entry <- entries!(definitions[kind]), do: entry!(row, plugin, kind, entry)
  end

  defp entries!(entries) do
    Manifest.validate!(Schema.proper_list?(entries), "pgflow_group.entries")
    entries
  end

  defp validate_options!(plugin, opts) do
    Manifest.validate!(
      Keyword.keyword?(opts) and Keyword.keys(opts) -- [:scope, :max_concurrency] == [] and
        opts[:scope] in [:installation, :account] and
        (opts[:scope] == :account or plugin.activation == :installation) and
        Schema.positive?(Keyword.get(opts, :max_concurrency, 1)),
      "pgflow_group.options"
    )
  end

  defp entry!(row, plugin, kind, {module, opts}) do
    validate_options!(plugin, opts)

    Manifest.validate!(
      module in Application.spec(plugin.app, :modules) and Code.ensure_loaded?(module) and
        function_exported?(module, :__pgflow_definition__, 0) and
        function_exported?(module, :__pgflow_handler__, 1) and
        function_exported?(module, :__pgflow_slug__, 0) and
        function_exported?(module, :__authorized_steps__, 0) and
        (opts[:scope] == :installation or function_exported?(module, :authority, 3)),
      "pgflow_group.module"
    )

    definition = module.__pgflow_definition__()
    validate_definition!(definition, module, kind)

    %{
      owner: row.plugin_id,
      group: row.key,
      workload: row.options.workload,
      module: module,
      contract: plugin.contract_id,
      kind: kind,
      scope: opts[:scope],
      limits: Keyword.take(opts, [:max_concurrency]),
      inventory: if(definition.flow_type == :job, do: :jobs, else: :flows)
    }
  end

  defp entry!(_, _, _, _), do: raise(ArgumentError, "invalid pgflow_group entry")

  defp validate_definition!(
         %Definition{module: module, flow_type: type, steps: steps, slug: slug},
         module,
         kind
       ) do
    Manifest.validate!(
      is_atom(slug) and PgFlow.Slug.valid?(slug) and slug == module.__pgflow_slug__() and
        valid_steps?(type, kind, steps),
      "pgflow_group.definition"
    )

    Manifest.unique!(Enum.map(steps, & &1.slug), "pgflow_group.step")

    validate_steps!(module, type, steps)
  end

  defp validate_definition!(_, _, _), do: raise(ArgumentError, "invalid pgflow_group definition")

  defp validate_steps!(module, type, steps) do
    adapters = module.__authorized_steps__()
    expected = if type == :job, do: [:job], else: Enum.map(steps, & &1.slug)
    Manifest.validate!(Enum.sort(Map.keys(adapters)) == Enum.sort(expected), "pgflow_group.steps")

    for step <- steps do
      key = if type == :job, do: :job, else: step.slug
      name = adapters[key]

      Manifest.validate!(
        is_atom(name) and Atom.to_string(name) == adapter_name(key) and
          function_exported?(module, name, 2) and
          module.__pgflow_handler__(step.slug) == Function.capture(module, name, 2),
        "pgflow_group.execute_authorized"
      )
    end
  end

  defp adapter_name(:job), do: "execute_authorized"
  defp adapter_name(step), do: "execute_authorized_#{step}"

  defp valid_steps?(:job, kind, [_]), do: kind != :flows
  defp valid_steps?(:flow, kind, [_ | _]), do: kind != :jobs
  defp valid_steps?(_, _, _), do: false

  @authority_key {__MODULE__, :authority}

  @doc """
  Authorizes a generated handler in a short transaction, then executes `execute`
  outside any outer database transaction so external IO and cross-process work
  never hold a connection or installation lock.

  Inside `execute`, call `with_commit_check/1` (or pass `current_authority/0`
  to `with_commit_check/2` across processes) around local database writes that
  must re-verify installation/account generation atomically at commit time.
  """
  @spec run!(module(), atom(), term(), term(), (-> result)) :: result when result: term()
  def run!(module, step, input, context, execute) do
    case authorize_token(module, step, input, context) do
      {:ok, token} ->
        previous = Process.put(@authority_key, token)

        try do
          execute.()
        after
          restore_authority(previous)
        end

      {:error, :unavailable} ->
        raise "PgFlow plugin authority unavailable"
    end
  end

  @doc "Returns the verified authority token for the currently executing `run!/5` call, or `nil`."
  @spec current_authority() :: map() | nil
  def current_authority, do: Process.get(@authority_key)

  @doc """
  Executes `fun` inside a short transaction after reacquiring the installation
  lock and verifying that the captured authority token is still active and
  unchanged.

  `fun` must return `{:ok, result}` to commit or `{:error, reason}` to roll back.
  Returns `{:error, :stale_authority}` if the installation, account binding, or
  permission was disabled, replaced, or revoked since authorization.
  """
  @spec with_commit_check(map() | nil, (-> {:ok, result} | {:error, reason})) ::
          {:ok, result} | {:error, :stale_authority | reason}
        when result: term(), reason: term()
  def with_commit_check(token \\ current_authority(), fun) when is_function(fun, 0) do
    case token do
      %{module: _, scope: _} -> run_commit_check(token, fun)
      _ -> {:error, :stale_authority}
    end
  end

  defp run_commit_check(token, fun) do
    Repo.transact(fn ->
      Store.installation_lock()

      case verify_token(token) do
        :ok -> fun.()
        {:error, :stale_authority} = error -> error
      end
    end)
  end

  @doc "Checks local selection and the current deployment before a dynamic start or attempt."
  @spec current(module()) :: map() | nil
  def current(module) do
    case current_installation(module) do
      {entry, _installation} -> entry
      nil -> nil
    end
  end

  defp authorize_token(module, step, input, context) do
    result =
      Repo.transact(fn ->
        Store.installation_lock()

        with {entry, installation} <- current_installation(module),
             true <- Map.has_key?(module.__authorized_steps__(), step),
             {:ok, token} <- authorize(entry.scope, entry, installation, step, input, context) do
          {:ok, token}
        else
          _ -> {:error, :unavailable}
        end
      end)

    case result do
      {:ok, token} -> {:ok, token}
      _ -> {:error, :unavailable}
    end
  end

  defp current_installation(module) do
    catalog = Plugins.catalog()

    with %{owner: id, contract: contract} = entry <-
           Enum.find(Map.get(catalog, :pgflow_groups, []), &(&1.module == module)),
         %{contract_id: ^contract, activation: mode} <- catalog.by_id[id],
         true <- GoodBase.PgFlow.consumer?(entry.workload),
         %{contract_id: ^contract, mode: ^mode} = installation <- Store.installation(id),
         true <- eligible?(installation) do
      {entry, installation}
    else
      _ -> nil
    end
  end

  defp eligible?(%{mode: :installation, status: :active, enabled: true} = row),
    do: match?({:ok, _}, ActivationCatalog.lookup(row))

  defp eligible?(%{mode: mode, status: :scoped}) when mode in [:managed, :account], do: true
  defp eligible?(_), do: false

  defp authorize(:installation, entry, installation, step, _, _) do
    {:ok,
     %{
       module: entry.module,
       step: step,
       scope: :installation,
       plugin_id: entry.owner,
       contract_id: entry.contract,
       installation_generation: installation.generation
     }}
  end

  defp authorize(:account, entry, installation, step, input, context) do
    with {%GoodBase.Accounts.Scope{account: %{id: account}} = scope, permission, generation}
         when is_binary(permission) and is_binary(generation) <-
           entry.module.authority(step, input, context),
         :ok <- Store.access(account),
         %{enabled: true, generation: ^generation} = row <- Store.get(account, entry.owner),
         {:ok, _} <- ActivationCatalog.lookup(row),
         {:ok, _} <- Authorization.authorize(scope, permission) do
      {:ok,
       %{
         module: entry.module,
         step: step,
         scope: :account,
         plugin_id: entry.owner,
         contract_id: entry.contract,
         installation_generation: installation.generation,
         account_id: account,
         binding_generation: generation,
         scope_ctx: scope,
         permission: permission
       }}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp verify_token(%{
         module: module,
         scope: :installation,
         contract_id: contract,
         installation_generation: generation
       }) do
    case current_installation(module) do
      {%{contract: ^contract}, %{generation: ^generation}} -> :ok
      _ -> {:error, :stale_authority}
    end
  end

  defp verify_token(%{
         module: module,
         scope: :account,
         plugin_id: plugin_id,
         contract_id: contract,
         installation_generation: installation_generation,
         account_id: account,
         binding_generation: generation,
         scope_ctx: scope,
         permission: permission
       }) do
    with {%{contract: ^contract}, %{generation: ^installation_generation}} <-
           current_installation(module),
         :ok <- Store.access(account),
         %{enabled: true, generation: ^generation} = row <- Store.get(account, plugin_id),
         {:ok, _} <- ActivationCatalog.lookup(row),
         {:ok, _} <- Authorization.authorize(scope, permission) do
      :ok
    else
      _ -> {:error, :stale_authority}
    end
  end

  defp verify_token(_), do: {:error, :stale_authority}

  defp restore_authority(nil), do: Process.delete(@authority_key)
  defp restore_authority(previous), do: Process.put(@authority_key, previous)
end
