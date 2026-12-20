defmodule GoodBase.Accounts.ScopeLoader do
  @moduledoc """
  Enriches scope assigns, leaving identity and permissions under core control.

  Legacy loaders replace assigns in order. Native contributions add string
  assigns in dispatch order, with later values winning. Each native handler
  sees the completed legacy fold in the trusted context. Read contributions
  with `Scope.get_assign(scope, {ScopeLoader, :installation})` or
  `Scope.get_assign(scope, {ScopeLoader, :account})`. Account reloads clear
  the latter before loaders run. Failed account contributions omit enrichment so
  owners can still manage the account. Never use these values as grants.

  The `:user`, `:account`, `:api` and `:mcp` loaders run only for people and
  admin keys, so they may rely on `scope.user`. Service accounts, both internal
  executions and external credentials, have no user. They run the modules in
  `config :goodbase, GoodBase.ServiceAccounts, loaders: [...]` instead, with the
  `:service_account` context. Only the assigns those return are kept.
  """
  @behaviour GoodBase.Hooks.Source

  alias GoodBase.Accounts.Scope
  alias GoodBase.{DomainExtensions, Hooks}
  alias GoodBase.Hooks.{Context, Definition, Dispatcher, Runtime}

  @installation "accounts.scope.installation"
  @account "accounts.scope.account"

  @type context :: :user | :account | :api | :mcp
  @callback load_scope(Scope.t(), context()) :: Scope.t()

  @impl true
  def hooks do
    for {key, scope, consumers} <- [
          {@installation, :installation, [:host]},
          {@account, :account, [:host, :plugin]}
        ] do
      %Definition{
        key: key,
        version: 1,
        kind: :contribute,
        scope: scope,
        consumers: consumers,
        input: %{"context" => :string},
        output: %{"key" => :string, "value" => :string}
      }
    end
  end

  @doc "The configured scope loaders."
  @spec loaders() :: [module()]
  def loaders,
    do: DomainExtensions.entries(GoodBase.Accounts, :scope_loaders, :extra_scope_loaders)

  @doc "Checks all configured loaders."
  @spec validate!() :: :ok
  def validate!, do: DomainExtensions.validate!(loaders(), __MODULE__)

  @doc "Rejects a second registration of a configured loader."
  @spec validate_overlap!(Runtime.t()) :: :ok
  def validate_overlap!(rt), do: validate_overlap!(rt, loaders())

  defp validate_overlap!(rt, modules) do
    for key <- [@installation, @account],
        h <- Map.get(rt.catalog.handlers, key, []),
        {mod, slot} <- Enum.with_index(modules),
        {mod, :load_scope} in h.legacy or
          (h.owner == :host and h.id == "scope.load_scope.slot_#{slot}") do
      raise ArgumentError,
            "#{key} #{inspect(h.provider)} #{h.id} overlaps scope slot #{slot} #{inspect(mod)}.load_scope/2"
    end

    :ok
  end

  @doc "Applies the private loader fold followed by independent native assigns."
  @spec load(Scope.t(), context()) :: Scope.t()
  def load(scope, context) do
    rt = Hooks.runtime()
    modules = loaders()
    :ok = validate_overlap!(rt, modules)

    scope
    |> reset_account(context)
    |> load_legacy(modules, context)
    |> contribute(rt, context)
  end

  defp reset_account(scope, :account),
    do: %{scope | assigns: Map.delete(scope.assigns, {__MODULE__, :account})}

  defp reset_account(scope, _context), do: scope

  defp load_legacy(scope, modules, context) do
    Enum.reduce(modules, scope, fn module, current ->
      %Scope{assigns: assigns} = module.load_scope(current, context)
      %{current | assigns: assigns}
    end)
  end

  defp contribute(loaded, rt, context) do
    {key, namespace} =
      if is_nil(loaded.account),
        do: {@installation, {__MODULE__, :installation}},
        else: {@account, {__MODULE__, :account}}

    if Map.has_key?(rt.catalog.handlers, key) do
      ctx = if key == @account, do: Context.account!(loaded), else: Context.installation!(loaded)
      input = %{"context" => Atom.to_string(context)}

      case Dispatcher.contribute(rt, ctx, key, input) do
        {:ok, []} ->
          loaded

        {:ok, items} ->
          values = Map.new(items, &{&1["key"], &1["value"]})
          current = Scope.get_assign(loaded, namespace, %{})
          Scope.put_assign(loaded, namespace, Map.merge(current, values))

        {:error, _} when key == @account ->
          reset_account(loaded, :account)

        {:error, error} ->
          raise "scope loader #{key} failed: #{error.code}"
      end
    else
      loaded
    end
  end
end
