defmodule GoodBase.Hooks.DeliveryTest do
  use GoodBase.DataCase, async: true
  alias GoodBase.Hooks.{Catalog, Dispatcher, Runtime}
  alias GoodBase.HooksFixtures

  alias GoodBase.HooksFixtures.{
    Domain,
    FakeActivation,
    FakeAdmission,
    RecordingCallback,
    RecordingDelivery,
    Settings
  }

  @plugin "acme.loyalty"
  @cart "commerce.cart.total"
  @order "commerce.order.completed"
  @payload %{"order_id" => "one", "total_cents" => 900}
  setup do
    HooksFixtures.scenario()
  end

  defp cart(total), do: %{"subtotal_cents" => total, "total_cents" => total}

  defp commit(rt, c) do
    Repo.transact(fn ->
      with :ok <- Dispatcher.emit(rt, c, @order, @payload), do: {:ok, :done}
    end)
  end

  defmodule Router do
    @behaviour GoodBase.Hooks.Delivery
    def candidates(_, ids), do: ids
    def stage(event, targets, _), do: RecordingDelivery.stage(event, targets, self())
  end

  defmodule FailingObserver do
    @behaviour GoodBase.Hooks.Observer
    def handle(_, _), do: {:error, :stale_binding}
  end

  test "an observer error cannot signal framework retirement", %{a: a} do
    observer = %{Domain.handler(:emit, "observer") | key: @order, callback: FailingObserver}
    Process.put(:handlers, [observer])
    r = HooksFixtures.runtime!(providers: [Domain])
    assert {:ok, :done} = commit(r, a)
    assert_received {:committed, event, targets}
    target = Enum.find(targets, &(&1.owner == :host))
    assert {:error, {:observer_failed, :stale_binding}} = Dispatcher.deliver(r, event, target)
  end

  test "routing narrows installed candidates before activation and preserves the audience", %{
    a: a
  } do
    r = HooksFixtures.runtime!(delivery: {Router, []})
    assert {:ok, [%{id: "award"}]} = Dispatcher.effective(r, a, @order)
    FakeActivation.fail()
    assert {:ok, :done} = commit(r, a)
    assert_received {:committed, _, [%{owner: :audience}]}
    FakeActivation.recover()
    id = {@order, {:plugin, @plugin}, "award"}

    routed = HooksFixtures.runtime!(delivery: {Router, [id]})
    assert {:ok, :done} = commit(routed, a)
    assert_received {:committed, _, [%{owner: :audience}, %{handler_id: "award"}]}

    for ids <- [:bad, [id | :bad], [id, id], [{@order, {:plugin, @plugin}, "unknown"}]] do
      bad = HooksFixtures.runtime!(delivery: {Router, ids})
      assert {:error, %{code: :selection_failed}} = commit(bad, a)
    end

    refute_received {:committed, _, _}
  end

  test "installed and effective discovery, generation rotation and stale selection", %{
    rt: rt,
    a: a,
    b: b
  } do
    assert {:ok, [%{id: "discount"}]} = Catalog.handlers(rt.catalog, @cart)
    assert {:ok, [_]} = Dispatcher.effective(rt, a, @cart)
    assert {:ok, []} = Dispatcher.effective(rt, b, @cart)
    binding = FakeActivation.enable(a.account_id, @plugin, ["discount", "award"])
    assert binding == FakeActivation.enable(a.account_id, @plugin, ["award", "discount"])
    refute binding == FakeActivation.enable(a.account_id, @plugin, ["discount"])
    FakeActivation.barrier(fn -> FakeActivation.disable(a.account_id, @plugin) end)
    assert {:error, %{code: :stale_binding}} = Dispatcher.filter(rt, a, @cart, cart(1000))
    FakeActivation.fail()
    assert {:error, %{code: :selection_failed}} = Dispatcher.filter(rt, a, @cart, cart(1000))
  end

  test "shared loyalty scenario", scenario do
    HooksFixtures.Contract.loyalty(scenario, RecordingDelivery)
  end

  test "old targets never follow a re-enable and lookup failures remain distinguishable", %{
    rt: rt,
    a: a
  } do
    assert {:ok, :done} = commit(rt, a)
    assert_received {:committed, event, [_, target]}
    FakeActivation.fail()
    assert {:error, :selection_failed} = Dispatcher.deliver(rt, event, target)
    FakeActivation.recover()

    for bad <- [
          %{target | mode: :live},
          %{target | binding: nil},
          %{target | handler_id: "retired"}
        ] do
      assert {:error, :stale_binding} = Dispatcher.deliver(rt, event, bad)
    end

    for bad <- [
          %{event | occurred_at: %{event.occurred_at | utc_offset: 3600}},
          %{event | occurred_at: %{event.occurred_at | day: 32}},
          %{event | occurred_at: Map.delete(event.occurred_at, :year)},
          %{event | version: 2},
          %{event | account_id: Ecto.UUID.generate()},
          %{event | data: %{}}
        ] do
      assert {:error, :stale_binding} = Dispatcher.deliver(rt, bad, target)
    end

    assert {:error, :stale_binding} = Dispatcher.deliver(Runtime.build!([]), event, target)
    FakeActivation.disable(a.account_id, @plugin)
    assert {:error, :stale_binding} = Dispatcher.deliver(rt, event, target)
    FakeActivation.enable(a.account_id, @plugin, ["award"])
    assert {:error, :stale_binding} = Dispatcher.deliver(rt, event, target)
    refute_received {:points, _, _}
    assert {:ok, :done} = commit(rt, a)
    assert [:ok, :ok] = RecordingDelivery.drain(rt)
    assert_received {:points, _, 9}
  end

  test "local settings fixture observes only A and only after outer commit", %{a: a, b: b} do
    rt = HooksFixtures.runtime!(sources: [Settings], admission: {FakeAdmission, :settings})
    FakeActivation.enable(a.account_id, @plugin, ["defaults", "updated"])

    write = fn c ->
      Repo.transact(fn ->
        with {:ok, data} <-
               Dispatcher.filter(rt, c, "accounts.settings.defaults", %{"time_zone" => "Etc/UTC"}),
             :ok <- Dispatcher.emit(rt, c, "accounts.settings.updated", data),
             do: {:ok, data}
      end)
    end

    assert {:ok, %{"time_zone" => "Etc/UTC"}} = write.(b)
    refute_received {:committed, _, _}

    assert {:error, :rollback} =
             Repo.transact(fn ->
               assert {:ok, _} = write.(a)
               {:error, :rollback}
             end)

    refute_received {:committed, _, _}

    assert {:ok, :done} =
             Repo.transact(fn ->
               assert {:ok, %{"time_zone" => "Europe/Paris"}} = write.(a)
               refute_received {:committed, _, _}
               {:ok, :done}
             end)

    assert [:ok] = RecordingDelivery.drain(rt)
    assert_received {:settings, %{"time_zone" => "Europe/Paris"}}
    refute_received {:settings, _}
  end

  test "action writes and staged events roll back on veto, exception, staging failure or outer rollback",
       %{a: a} do
    Repo.query!("CREATE TEMP TABLE hook_probe (n int)")
    Process.put(:handlers, [Domain.handler(:action, "insert"), Domain.handler(:check, "guard")])

    r =
      HooksFixtures.runtime!(
        sources: [Domain, GoodBase.HooksFixtures.CommerceSource],
        providers: [Domain]
      )

    RecordingCallback.script("insert", fn _, _ ->
      Repo.query!("INSERT INTO hook_probe VALUES (1)")
      :ok
    end)

    RecordingCallback.script("guard", {:error, :veto})

    for outcome <- [:veto, :raise, :rollback, :stage] do
      Process.put(:staging_failure, outcome == :stage)

      write = fn ->
        Repo.transact(fn ->
          :ok = Dispatcher.action(r, a, "test.action", %{"n" => 1})

          with :ok <- Dispatcher.emit(r, a, @order, @payload) do
            case outcome do
              :veto -> Dispatcher.check(r, a, "test.check", %{"n" => 1})
              :raise -> raise "abort"
              :rollback -> Repo.rollback(:outer)
            end
          end
        end)
      end

      case outcome do
        :raise -> assert_raise RuntimeError, "abort", write
        :stage -> assert {:error, %{code: :staging_failed}} = write.()
        :veto -> assert {:error, %{code: :rejected}} = write.()
        :rollback -> assert {:error, :outer} = write.()
      end

      assert_received {:called, _, %{handler_id: "insert"}, _, true}
      assert Repo.query!("SELECT n FROM hook_probe").rows == []
      refute_received {:committed, _, _}
    end
  end

  test "domain rejects an impossible price before staging", %{a: a} do
    h = %{Domain.handler(:filter, "negative") | key: @cart}
    Process.put(:handlers, [h])
    RecordingCallback.script("negative", {:ok, %{"total_cents" => -1}})
    r = HooksFixtures.runtime!(providers: [Domain])

    assert {:error, :price} =
             Repo.transact(fn ->
               with {:ok, priced} <- Dispatcher.filter(r, a, @cart, cart(1000)),
                    true <- priced["total_cents"] in 0..priced["subtotal_cents"] do
                 Dispatcher.emit(r, a, @order, @payload)
               else
                 false -> {:error, :price}
               end
             end)

    refute_received {:committed, _, _}
  end
end
