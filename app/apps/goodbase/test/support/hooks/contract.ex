defmodule GoodBase.HooksFixtures.Contract do
  @moduledoc "Shared assertions for runtime factories with two accounts and a delivery recorder."
  import ExUnit.Assertions
  alias GoodBase.Hooks.Dispatcher
  alias GoodBase.Repo
  @cart "commerce.cart.total"
  @order "commerce.order.completed"
  def loyalty(%{rt: rt, a: a, b: b}, delivery) do
    for {n, total} <- [{1000, 900}, {2000, 1800}] do
      data = %{"subtotal_cents" => n, "total_cents" => n}
      assert {:ok, %{"total_cents" => ^total}} = Dispatcher.filter(rt, a, @cart, data)
      assert {:ok, ^data} = Dispatcher.filter(rt, b, @cart, data)
    end

    for c <- [b, a] do
      assert {:ok, _} =
               Repo.transact(fn ->
                 :ok =
                   Dispatcher.emit(rt, c, @order, %{
                     "order_id" => "one",
                     "total_cents" => if(c == a, do: 900, else: 1000)
                   })

                 {:ok, :done}
               end)
    end

    assert [:ok] = delivery.drain(rt)
    delivery.fail_next_durable()
    assert [:ok, {:error, :retry}] = delivery.drain(rt)
    assert_received {:attempt, event, %{handler_id: "award"} = target}
    assert event.account_id == a.account_id
    refute_received {:points, _, _}
    assert :ok = delivery.retry(rt, event, target)
    assert :ok = delivery.retry(rt, event, target)
    id = a.account_id
    assert_received {:points, ^id, 9}
    refute_received {:points, _, _}
  end
end
