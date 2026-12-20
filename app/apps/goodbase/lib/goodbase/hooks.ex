defmodule GoodBase.Hooks do
  @moduledoc """
  Synchronous extension points for trusted domains. Register source and provider modules
  under :goodbase, GoodBase.Hooks in config/user_app.exs. Named :extra_hook_sources
  and :extra_hook_providers precede the primary lists. Restart to change registrations.

  Authorize before dispatch and validate domain invariants afterwards. Propagate errors
  through Repo.transact/2. Only actions may write. Emit stages work for later delivery.
  """
  alias GoodBase.Accounts.{Lifecycle, ScopeLoader}
  alias GoodBase.Authorization.Policy
  alias GoodBase.{CatalogContributions, DomainExtensions, Plugins}
  alias GoodBase.Hooks.{Catalog, Context, Definition, Dispatcher, Error, Runtime}
  alias GoodBase.Hooks.RuleEngine.Boot

  @doc "Validates all declarations and atomically publishes a boot snapshot."
  @spec validate!((map() -> term())) :: :ok
  def validate!(validator \\ &CatalogContributions.validate_installation!/1) do
    runtime = build_runtime!(validator)

    :persistent_term.put(__MODULE__, runtime)
  end

  @doc "Returns the built-in and configured sources for boot and release validation."
  @spec sources() :: [module()]
  def sources do
    [
      Lifecycle.Invitation,
      Lifecycle.Operations,
      Lifecycle.MemberEvents,
      GoodBase.Templates,
      ScopeLoader,
      Policy,
      GoodBase.RateLimit,
      CatalogContributions,
      GoodBase.WebMCP.Hooks,
      GoodBase.Storage.Lifecycle
      | DomainExtensions.entries(__MODULE__, :sources, :extra_hook_sources)
    ]
  end

  @doc "Checks the exact boot configuration without publishing a snapshot."
  @spec build_runtime!() :: Runtime.t()
  def build_runtime!, do: build_runtime!(&CatalogContributions.validate_installation!/1)

  @doc "Combines the same host and package providers for boot and standalone candidates."
  @spec prepare!() :: {keyword(), Plugins.Catalog.t(), Catalog.t()}
  def prepare! do
    opts =
      Application.get_env(:goodbase, __MODULE__, [])
      |> Keyword.put(:sources, sources())
      |> merge_providers()
      |> Keyword.put(
        :providers,
        DomainExtensions.entries(__MODULE__, :providers, :extra_hook_providers)
      )

    Plugins.prepare!(opts)
  end

  defp build_runtime!(validator) do
    {opts, plugins, index} = prepare!()

    Plugins.with_candidate(plugins, fn ->
      catalog = Catalog.register!(index, Keyword.delete(opts, :rules))
      snapshot = CatalogContributions.collect!(%Runtime{catalog: catalog})

      CatalogContributions.with_snapshot(snapshot, fn ->
        Plugins.validate_catalog!(plugins)
        validator.(snapshot)
        opts = Boot.configure!(opts, plugins, index)

        runtime = %{
          Runtime.bind!(opts, catalog)
          | plugins: plugins,
            catalog_contributions: snapshot
        }

        validate_overlaps!(runtime)
      end)
    end)
  end

  defp merge_providers(opts) do
    configured = Keyword.get(opts, :rule_providers, [])

    extras =
      for provider <- GoodBase.Extensions.entries(:extra_rule_providers),
          provider not in configured,
          Code.ensure_loaded!(provider),
          not function_exported?(provider, :configured?, 0) or provider.configured?(),
          do: provider

    Keyword.put(opts, :rule_providers, extras ++ configured)
  end

  defp validate_overlaps!(runtime) do
    modules = Lifecycle.hooks()
    :ok = Lifecycle.Invitation.validate_overlap!(runtime, modules)
    :ok = Lifecycle.Operations.validate_overlap!(runtime, modules)
    :ok = GoodBase.Storage.Lifecycle.validate_overlap!(runtime)
    :ok = ScopeLoader.validate_overlap!(runtime)
    :ok = Policy.validate_overlap!(runtime)
    :ok = GoodBase.RateLimit.validate_overlap!(runtime)
    runtime
  end

  @doc "Returns the admitted node snapshot for transport and lifecycle adapters."
  @spec runtime() :: Runtime.t()
  def runtime do
    case :persistent_term.get(__MODULE__, nil) do
      nil ->
        validate!()
        :persistent_term.get(__MODULE__)

      snapshot ->
        snapshot
    end
  end

  @doc "Lists public definitions by key."
  @spec list() :: [Definition.t()]
  def list, do: Catalog.list(runtime().catalog)

  @doc "Fetches an exact public definition."
  @spec fetch(String.t()) :: {:ok, Definition.t()} | :error
  def fetch(key), do: Catalog.fetch(runtime().catalog, key)

  @doc "Lists installed handler summaries."
  @spec handlers(String.t()) :: {:ok, [map()]} | :error
  def handlers(key), do: Catalog.handlers(runtime().catalog, key)

  @doc "Lists effective host and plugin handlers without running them."
  @spec effective(Context.t(), String.t()) :: {:ok, [map()]} | {:error, Error.t()}
  def effective(ctx, key), do: Dispatcher.effective(runtime(), ctx, key)

  @doc "Runs narrowing guards until the first veto."
  @spec check(Context.t(), String.t(), map()) :: :ok | {:error, Error.t()}
  def check(ctx, key, data), do: Dispatcher.check(runtime(), ctx, key, data)

  @doc "Merges each validated patch into the current input."
  @spec filter(Context.t(), String.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def filter(ctx, key, data), do: Dispatcher.filter(runtime(), ctx, key, data)

  @doc "Concatenates contributions in dispatch order."
  @spec contribute(Context.t(), String.t(), map()) :: {:ok, [map()]} | {:error, Error.t()}
  def contribute(ctx, key, data), do: Dispatcher.contribute(runtime(), ctx, key, data)

  @doc "Runs transactional callbacks on the caller connection."
  @spec action(Context.t(), String.t(), map()) :: :ok | {:error, Error.t()}
  def action(ctx, key, data), do: Dispatcher.action(runtime(), ctx, key, data)

  @doc "Stages targets in a managed transaction."
  @spec emit(Context.t(), String.t(), map()) :: :ok | {:error, Error.t()}
  def emit(ctx, key, data), do: Dispatcher.emit(runtime(), ctx, key, data)

  @doc "Invokes one override or the host default."
  @spec resolve(Context.t(), String.t(), map(), (-> {:ok, map()} | {:error, term()})) ::
          {:ok, map()} | {:error, Error.t()}
  def resolve(ctx, key, data, default), do: Dispatcher.resolve(runtime(), ctx, key, data, default)
end
