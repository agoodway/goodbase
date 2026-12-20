defmodule GoodBase.HooksFixtures.CommerceSource do
  @moduledoc false
  @behaviour GoodBase.Hooks.Source
  alias GoodBase.Hooks.Definition

  def hooks do
    [
      %Definition{
        key: "commerce.cart.total",
        version: 1,
        kind: :filter,
        scope: :account,
        input: %{"subtotal_cents" => :integer, "total_cents" => :integer},
        writable: ["total_cents"],
        consumers: [:host, :plugin, :rule]
      },
      %Definition{
        key: "commerce.order.completed",
        version: 1,
        kind: :emit,
        scope: :account,
        input: %{"order_id" => :string, "total_cents" => :integer},
        consumers: [:host, :plugin, :rule],
        delivery: [:live, :durable],
        source: "/commerce/orders",
        observation: :account
      }
    ]
  end
end

defmodule GoodBase.HooksFixtures.Defaults do
  @moduledoc false
  @behaviour GoodBase.Hooks.Source
  @behaviour GoodBase.Hooks.Provider
  @behaviour GoodBase.Hooks.Callback
  alias GoodBase.Hooks.{Definition, Handler}

  def hooks,
    do: [
      %Definition{
        key: "accounts.create.defaults",
        scope: :installation,
        kind: :filter,
        version: 1,
        input: %{"time_zone" => :string},
        writable: ["time_zone"]
      }
    ]

  def handlers,
    do: [
      %Handler{
        key: "accounts.create.defaults",
        id: "defaults",
        version: 1,
        kind: :filter,
        callback: __MODULE__
      }
    ]

  def call(_, _), do: {:ok, %{"time_zone" => "Europe/Paris"}}
end

defmodule GoodBase.HooksFixtures.Settings do
  @moduledoc false
  @behaviour GoodBase.Hooks.Source
  @behaviour GoodBase.Hooks.Callback
  @behaviour GoodBase.Hooks.Observer
  alias GoodBase.Hooks.Definition

  def hooks do
    base = %Definition{
      scope: :account,
      version: 1,
      consumers: [:host, :plugin],
      input: %{"time_zone" => :string}
    }

    [
      %{base | key: "accounts.settings.defaults", kind: :filter, writable: ["time_zone"]},
      %{
        base
        | key: "accounts.settings.updated",
          kind: :emit,
          source: "/accounts/settings",
          delivery: [:live]
      }
    ]
  end

  def call(_, _), do: {:ok, %{"time_zone" => "Europe/Paris"}}

  def handle(event, _) do
    send(self(), {:settings, event.data})
    :ok
  end
end

defmodule GoodBase.HooksFixtures.Loyalty do
  @moduledoc false
  @behaviour GoodBase.Hooks.Callback
  @behaviour GoodBase.Hooks.Observer
  def call(_, %{"total_cents" => n}), do: {:ok, %{"total_cents" => div(n * 9, 10)}}

  def handle(event, target) do
    unless Process.put({:awarded, event.id, target}, true),
      do: send(self(), {:points, event.account_id, div(event.data["total_cents"], 100)})

    :ok
  end
end

defmodule GoodBase.HooksFixtures.FakeAdmission do
  @moduledoc false
  @behaviour GoodBase.Hooks.Admission
  alias GoodBase.Hooks.Handler
  alias GoodBase.HooksFixtures.{Loyalty, Settings}
  def handlers(_, list) when is_list(list), do: list

  def handlers(_, :settings),
    do: [
      handler("accounts.settings.defaults", "defaults", :filter, :sync, Settings),
      handler("accounts.settings.updated", "updated", :emit, :live, Settings)
    ]

  def handlers(_, :loyalty),
    do: [
      handler("commerce.cart.total", "discount", :filter, :sync, Loyalty),
      handler("commerce.order.completed", "award", :emit, :durable, Loyalty)
    ]

  defp handler(key, id, kind, mode, callback),
    do: %Handler{
      owner: {:plugin, "acme.loyalty"},
      key: key,
      version: 1,
      id: id,
      kind: kind,
      mode: mode,
      callback: callback,
      priority: 50
    }
end

defmodule GoodBase.HooksFixtures.FakeActivation do
  @moduledoc false
  @behaviour GoodBase.Hooks.Activation
  alias GoodBase.Hooks.Binding

  def enable(account, plugin, capabilities, handle \\ self()) do
    key = {handle, account, plugin}
    caps = MapSet.new(capabilities)

    case Process.get(key) do
      {^caps, b} ->
        b

      _ ->
        b = %Binding{account_id: account, plugin_id: plugin, generation: Ecto.UUID.generate()}
        Process.put(key, {caps, b})
        b
    end
  end

  def disable(account, plugin, handle \\ self()), do: Process.delete({handle, account, plugin})
  def fail(handle \\ self()), do: Process.put({handle, :failure}, true)
  def recover(handle \\ self()), do: Process.delete({handle, :failure})
  def barrier(fun, handle \\ self()), do: Process.put({handle, :barrier}, fun)

  def select(account, candidates, handle) do
    rows =
      for %{owner: {:plugin, p} = owner, id: id, key: key} <- candidates,
          {caps, b} <- [Process.get({handle, account, p})],
          MapSet.member?(caps, id),
          do: {{key, owner, id}, b}

    if fun = Process.delete({handle, :barrier}), do: fun.()
    if Process.get({handle, :failure}), do: {:error, :offline}, else: {:ok, rows}
  end

  def current?(b, {_, {:plugin, p}, id}, handle) do
    case Process.get({handle, b.account_id, p}) do
      {caps, ^b} ->
        if Process.get({handle, :failure}), do: {:error, :offline}, else: MapSet.member?(caps, id)

      _ ->
        false
    end
  end
end

defmodule GoodBase.HooksFixtures.RecordingCallback do
  @moduledoc false
  @behaviour GoodBase.Hooks.Callback
  def script(id, result), do: Process.put({__MODULE__, id}, result)

  def call(inv, data) do
    send(self(), {:called, self(), inv, data, GoodBase.Repo.managed_transaction?()})

    case Process.get({__MODULE__, inv.handler_id}, :ok) do
      fun when is_function(fun, 2) -> fun.(inv, data)
      value -> value
    end
  end
end

defmodule GoodBase.HooksFixtures.FakeRules do
  @moduledoc false
  @behaviour GoodBase.Hooks.Rules
  alias GoodBase.HooksFixtures.RecordingCallback
  def actions(state), do: state.actions
  def select(_, d, _, state), do: {:ok, Map.get(state.rows, d.key, [])}
  def invalidate(r), do: Process.put({:invalid, r.id, r.revision}, true)

  def current?(r, state),
    do:
      not Process.get({:invalid, r.id, r.revision}, false) and
        Enum.any?(state.rows, fn {_, rows} -> r in rows end)

  defdelegate call(inv, data), to: RecordingCallback

  def handle(event, target) do
    send(self(), {:rule, event, target})
    :ok
  end
end

defmodule GoodBase.HooksFixtures.RecordingDelivery do
  @moduledoc false
  @behaviour GoodBase.Hooks.Delivery
  alias GoodBase.Hooks.Dispatcher

  def stage(event, targets, pid) do
    if Process.get(:staging_failure) do
      {:error, :unavailable}
    else
      GoodBase.Repo.after_commit(fn -> send(pid, {:committed, event, targets}) end)
    end
  end

  def fail_next_durable, do: Process.put(:fail_first, true)

  def drain(rt) do
    receive do
      {:committed, event, targets} -> Enum.map(targets, &retry(rt, event, &1))
    after
      0 -> []
    end
  end

  def retry(rt, event, target) do
    send(self(), {:attempt, event, target})

    if target.mode == :durable and Process.delete(:fail_first) == true,
      do: {:error, :retry},
      else: Dispatcher.deliver(rt, event, target)
  end
end

defmodule GoodBase.HooksFixtures do
  @moduledoc false
  alias GoodBase.Accounts.Scope
  alias GoodBase.Hooks.{Context, Runtime}
  alias GoodBase.HooksFixtures.{CommerceSource, FakeActivation, FakeAdmission, RecordingDelivery}

  def account(id \\ Ecto.UUID.generate()),
    do: Context.account!(%Scope{account: %GoodBase.Accounts.Account{id: id}})

  def runtime!(opts \\ []) do
    Keyword.merge(
      [
        sources: [CommerceSource],
        admission: {FakeAdmission, :loyalty},
        activation: {FakeActivation, self()},
        delivery: {RecordingDelivery, self()}
      ],
      opts
    )
    |> Runtime.build!()
  end

  def scenario(opts \\ []) do
    a = account()
    FakeActivation.enable(a.account_id, "acme.loyalty", ["discount", "award"])
    %{a: a, b: account(), rt: runtime!(opts)}
  end
end

defmodule GoodBase.HooksFixtures.Domain do
  @moduledoc false
  @behaviour GoodBase.Hooks.Source
  @behaviour GoodBase.Hooks.Provider
  alias GoodBase.Hooks.{Definition, Handler}
  alias GoodBase.HooksFixtures.RecordingCallback

  def hooks do
    Process.get(:definitions) ||
      for kind <- [:check, :filter, :contribute, :resolve, :action, :emit] do
        %Definition{
          kind: kind,
          key: "test.#{kind}",
          scope: :account,
          version: 1,
          consumers: [:host, :plugin, :rule],
          input: %{"n" => :integer},
          output: if(kind in [:resolve, :contribute], do: %{"n" => :integer}),
          writable: if(kind == :filter, do: ["n"], else: []),
          source: if(kind == :emit, do: "/test"),
          delivery: if(kind == :emit, do: [:live], else: [])
        }
      end
  end

  def handlers, do: Process.get(:handlers, [])

  def handler(kind, id, priority \\ 100) do
    mode =
      case kind do
        :resolve -> :override
        :emit -> :live
        _ -> :sync
      end

    %Handler{
      key: "test.#{kind}",
      kind: kind,
      id: id,
      priority: priority,
      mode: mode,
      version: 1,
      callback: RecordingCallback
    }
  end
end
