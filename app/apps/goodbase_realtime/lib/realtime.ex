defmodule GoodBase.Realtime do
  @moduledoc "Private account-wide refresh hints. An empty registry disables realtime."
  @behaviour GoodBase.Hooks.Source

  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization.Catalog
  alias GoodBase.Hooks

  @authorize "realtime.resource.authorize"

  @impl true
  def hooks do
    [
      %Hooks.Definition{
        key: @authorize,
        version: 1,
        kind: :check,
        scope: :account,
        input: %{"resource" => :string, "permission" => :string}
      }
    ]
  end

  @doc "Runs additional resource checks after the socket has authorized the account permission."
  @spec check_access(Scope.t(), String.t(), keyword()) :: :ok | :denied | {:error, :unavailable}
  def check_access(scope, name, spec) do
    with true <- allowed?(spec, scope),
         :ok <-
           Hooks.check(Hooks.Context.account!(scope), @authorize, %{
             "resource" => name,
             "permission" => spec[:permission]
           }) do
      :ok
    else
      {:error, %Hooks.Error{code: :rejected, reason: :unavailable}} -> {:error, :unavailable}
      {:error, %Hooks.Error{code: :rejected}} -> :denied
      {:error, %Hooks.Error{}} -> {:error, :unavailable}
      {:error, :unavailable} -> {:error, :unavailable}
      _ -> :denied
    end
  end

  defp allowed?(spec, scope) do
    case Keyword.fetch(spec, :authorize) do
      :error -> true
      {:ok, policy} -> policy.(scope)
    end
  end

  @doc "Lists the configured account-wide resources."
  @spec resources() :: keyword()
  def resources, do: Application.get_env(:goodbase_realtime, :resources, [])

  @doc "Looks up a public name without interning client input."
  @spec resource(String.t()) :: keyword() | nil
  def resource(name) do
    Enum.find_value(resources(), fn {key, spec} -> if Atom.to_string(key) == name, do: spec end)
  end

  @doc "Checks audience, permission and source allowlists before admission."
  @spec validate!() :: :ok
  def validate! do
    true =
      Keyword.keyword?(resources()) and Enum.uniq_by(resources(), &elem(&1, 0)) == resources()

    for {name, spec} <- resources() do
      true = Atom.to_string(name) =~ ~r/\A[a-z][a-z0-9_]{0,62}\z/
      :account = spec[:audience]
      true = not Keyword.has_key?(spec, :authorize) or is_function(spec[:authorize], 1)
      Catalog.fetch!(Keyword.fetch!(spec, :permission))

      for source <- Keyword.get(spec, :sources, []) do
        [_ | _] = source[:operations]
        true = Enum.all?(source[:operations], &(&1 in [:insert, :update, :delete]))
        true = source[:stream] =~ ~r/\A[a-z_][a-z0-9_]{0,62}\z/
        true = source[:table] =~ ~r/\A[a-z_][a-z0-9_]{0,62}\.[a-z_][a-z0-9_]{0,62}\z/
      end
    end

    :ok
  end

  @doc false
  @spec topic(String.t(), String.t()) :: String.t()
  def topic(id, name), do: "realtime:#{id}:#{name}"

  @doc "Publish after commit. No row data is accepted."
  @spec invalidate(String.t(), String.t()) :: :ok | {:error, term()}
  def invalidate(id, name) do
    with {:ok, ^id} <- Ecto.UUID.cast(id),
         spec when is_list(spec) <- resource(name),
         :account <- spec[:audience] do
      Phoenix.PubSub.broadcast(GoodBase.PubSub, topic(id, name), {:invalidate, id, name})
    else
      _ -> {:error, :unknown_target}
    end
  end
end

defmodule GoodBase.Realtime.CDCDestination do
  @moduledoc "CDC map adapter. Transfers are safe only for empty, unordered projections."
  alias GoodBase.Realtime
  @doc "Rebuild from the HTTP snapshot after a source gap."
  @spec recovery() :: :snapshot
  def recovery, do: :snapshot
  @doc "Accept independent hints for both accounts on transfer."
  @spec transfer_invalidation?() :: true
  def transfer_invalidation?, do: true

  @doc "Require a registered source and an empty projection."
  @spec validate!(map(), map()) :: :ok
  def validate!(context, %{"fields" => [], "resource" => name} = route)
      when map_size(route) == 2 do
    :ok = Realtime.validate!()
    true = matches?(context, name)
    :ok
  end

  defp matches?(change, name) do
    spec = Realtime.resource(name)

    spec[:audience] == :account and
      Enum.any?(spec[:sources] || [], fn source ->
        source[:stream] == change["stream"] and source[:table] == change["table"] and
          Enum.any?(source[:operations], &(Atom.to_string(&1) == change["operation"]))
      end)
  end

  @doc "Publish only while the original source is allowed."
  @spec deliver(map(), map()) :: :ok | {:error, term()}
  def deliver(
        %{"version" => 1, "fields" => fields, "account_id" => id} = change,
        %{"resource" => name, "fields" => []} = route
      )
      when fields == %{} and map_size(route) == 2 do
    if matches?(change, name), do: Realtime.invalidate(id, name), else: {:error, :disabled}
  end
end

defmodule GoodBase.Realtime.Application do
  @moduledoc false
  use Application
  alias GoodBase.Realtime.Runtime
  @impl true
  def start(_, args), do: Runtime.start_link(args)
end

defmodule GoodBase.Realtime.Runtime do
  @moduledoc false
  use Supervisor

  @doc "Validate the registry before either host admits subscriptions."
  @spec start_link(term()) :: Supervisor.on_start()
  def start_link(_) do
    :ok = GoodBase.Realtime.validate!()
    Supervisor.start_link(__MODULE__, [])
  end

  @impl true
  def init([]), do: Supervisor.init([GoodBase.Realtime.Limits], strategy: :one_for_one)
end
