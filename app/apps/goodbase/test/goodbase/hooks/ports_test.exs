defmodule GoodBase.Hooks.PortsTest do
  use GoodBase.DataCase, async: true
  alias GoodBase.Hooks.{Binding, Dispatcher, Handler, Rule}
  alias GoodBase.HooksFixtures
  alias GoodBase.HooksFixtures.{FakeRules, RecordingDelivery}
  @cart "commerce.cart.total"
  @order "commerce.order.completed"
  @plugin {:plugin, "acme.loyalty"}
  defmodule InvalidActivation do
    @behaviour GoodBase.Hooks.Activation
    def select(_, _, rows), do: {:ok, rows}
    def current?(_, _, _), do: raise("must validate every selection before execution")
  end

  test "activation may return only unique exact candidates for this account" do
    a = HooksFixtures.account()

    b = %Binding{
      account_id: a.account_id,
      plugin_id: "acme.loyalty",
      generation: Ecto.UUID.generate()
    }

    id = {@cart, @plugin, "discount"}

    for rows <- [
          [{id, b}, {id, b}],
          [{id, %{b | account_id: Ecto.UUID.generate()}}],
          [{id, %{b | plugin_id: "foreign"}}],
          [{id, %{b | generation: "1"}}],
          [{{@cart, @plugin, "unknown"}, b}],
          [{id, Map.put(b, :callback, Enum)}],
          [{id, b} | :invalid],
          [:malformed]
        ] do
      r = HooksFixtures.runtime!(activation: {InvalidActivation, rows})

      assert {:error, %{code: :selection_failed}} =
               Dispatcher.filter(r, a, @cart, %{"total_cents" => 1, "subtotal_cents" => 1})
    end
  end

  test "durable rule targets pin account, mapped inputs and revision" do
    a = HooksFixtures.account()

    template = %Handler{
      key: @order,
      id: "marker",
      version: 1,
      kind: :emit,
      mode: :durable,
      callback: FakeRules
    }

    selection = %Rule{
      account_id: a.account_id,
      id: Ecto.UUID.generate(),
      revision: 2,
      priority: 20,
      action_id: "marker",
      inputs: %{"value" => 5}
    }

    state = %{actions: %{{@order, "marker"} => template}, rows: %{@order => [selection]}}
    r = HooksFixtures.runtime!(rules: {FakeRules, state})
    data = %{"order_id" => "a", "total_cents" => 900}

    assert {:ok, :done} =
             Repo.transact(fn ->
               :ok = Dispatcher.emit(r, a, @order, data)
               {:ok, :done}
             end)

    assert_received {:committed, event, [%{owner: :audience}, %{rule: ^selection} = target]}

    assert {:error, :stale_binding} =
             Dispatcher.deliver(r, %{event | account_id: Ecto.UUID.generate()}, target)

    assert :ok = RecordingDelivery.retry(r, event, target)
    assert_received {:rule, ^event, ^target}
    FakeRules.invalidate(selection)
    assert {:error, :stale_binding} = Dispatcher.deliver(r, event, target)
    refute_received {:rule, _, _}
  end
end
