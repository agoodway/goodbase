defmodule GoodBase.Hooks.DispatcherTest do
  use GoodBase.DataCase, async: true
  alias GoodBase.Hooks.{Context, Dispatcher, Rule, Runtime}
  alias GoodBase.HooksFixtures

  alias GoodBase.HooksFixtures.{
    Defaults,
    Domain,
    FakeActivation,
    FakeAdmission,
    FakeRules,
    RecordingCallback
  }

  import GoodBase.HooksFixtures.Domain, only: [handler: 2, handler: 3]
  @data %{"n" => 1}
  setup do
    %{ctx: HooksFixtures.account()}
  end

  defp runtime(handlers, ports \\ []) do
    Process.put(:handlers, handlers)
    Runtime.build!([sources: [Domain], providers: [Domain]] ++ ports)
  end

  test "all empty folds and managed transaction requirement", %{ctx: c} do
    r = runtime([])
    assert :ok = Dispatcher.check(r, c, "test.check", @data)
    assert {:ok, @data} = Dispatcher.filter(r, c, "test.filter", @data)
    assert {:ok, []} = Dispatcher.contribute(r, c, "test.contribute", @data)
    assert {:ok, @data} = Dispatcher.resolve(r, c, "test.resolve", @data, fn -> {:ok, @data} end)

    assert {:error, %{code: :transaction_required}} =
             Dispatcher.action(r, c, "test.action", @data)

    assert {:error, %{code: :transaction_required}} = Dispatcher.emit(r, c, "test.emit", @data)

    assert {:ok, :done} =
             Repo.transact(fn ->
               assert :ok = Dispatcher.action(r, c, "test.action", @data)
               assert :ok = Dispatcher.emit(r, c, "test.emit", @data)
               {:ok, :done}
             end)
  end

  test "closed schemas and trusted tenant", %{ctx: c} do
    r = runtime([])
    assert {:error, %{code: :unknown_hook}} = Dispatcher.check(r, c, "bad", @data)
    assert {:error, %{code: :wrong_kind}} = Dispatcher.check(r, c, "test.filter", @data)

    for bad <- [%{}, %{n: 1}, %{"n" => "1"}, Map.put(@data, "account_id", c.account_id), c] do
      assert {:error, %{code: :invalid_input}} = Dispatcher.check(r, c, "test.check", bad)
    end

    for bad <- [
          nil,
          Context.installation!(nil),
          %{c | account_id: Ecto.UUID.generate()},
          %{c | scope: %{c.scope | account_user: %{account_id: Ecto.UUID.generate()}}}
        ] do
      assert {:error, %{code: :invalid_context}} = Dispatcher.check(r, bad, "test.check", @data)
    end
  end

  test "installation identity and protected fields" do
    c = Context.installation!(nil)
    key = "accounts.create.defaults"
    input = %{"time_zone" => "Etc/UTC"}
    assert {:ok, ^input} = Dispatcher.filter(Runtime.build!(sources: [Defaults]), c, key, input)
    Process.put(:handlers, [%{handler(:filter, "bad") | key: key}])
    RecordingCallback.script("bad", {:ok, %{"status" => "active"}})
    r = Runtime.build!(sources: [Defaults], providers: [Domain])
    assert {:error, %{code: :invalid_return}} = Dispatcher.filter(r, c, key, input)
  end

  test "first veto, invalid result, throw and raise preserve control flow", %{ctx: c} do
    r = runtime([handler(:check, "later"), handler(:check, "first", -1)])
    RecordingCallback.script("first", {:error, :opaque})

    assert {:error, %{code: :rejected, reason: :opaque, handler_id: "first"}} =
             Dispatcher.check(r, c, "test.check", @data)

    RecordingCallback.script("first", :allow)
    assert {:error, %{code: :invalid_return}} = Dispatcher.check(r, c, "test.check", @data)
    RecordingCallback.script("first", fn _, _ -> throw(:abort) end)
    assert catch_throw(Dispatcher.check(r, c, "test.check", @data)) == :abort
    RecordingCallback.script("first", fn _, _ -> raise "private" end)
    assert_raise RuntimeError, "private", fn -> Dispatcher.check(r, c, "test.check", @data) end
    refute_received {:called, _, %{handler_id: "later"}, _, _}
  end

  test "contributions preserve duplicates and handler order", %{ctx: c} do
    r = runtime([handler(:contribute, "z"), handler(:contribute, "a")])
    RecordingCallback.script("a", {:ok, [@data, @data]})
    RecordingCallback.script("z", {:ok, [%{"n" => 2}]})

    assert {:ok, [@data, @data, %{"n" => 2}]} =
             Dispatcher.contribute(r, c, "test.contribute", @data)
  end

  test "malformed contributions stop the fold before later handlers", %{ctx: c} do
    r = runtime([handler(:contribute, "first"), handler(:contribute, "later")])

    for items <- [@data, [@data, %{"n" => nil}], [@data | :invalid]] do
      RecordingCallback.script("first", {:ok, items})

      assert {:error, %{code: :invalid_return, handler_id: "first"}} =
               Dispatcher.contribute(r, c, "test.contribute", @data)
    end

    refute_received {:called, _, %{handler_id: "later"}, _, _}
  end

  test "resolver calls the default once and validates its result", %{ctx: c} do
    r = runtime([])

    for {result, expected} <- [
          {{:ok, @data}, {:ok, @data}},
          {{:ok, %{}}, :invalid_return},
          {{:error, :veto}, :rejected}
        ] do
      actual =
        Dispatcher.resolve(r, c, "test.resolve", @data, fn ->
          send(self(), :default)
          result
        end)

      assert_received :default
      refute_received :default

      case expected do
        {:ok, _} -> assert actual == expected
        code -> assert {:error, %{code: ^code, handler_id: nil}} = actual
      end
    end
  end

  test "override errors never fall back and conflicts run neither callback", %{ctx: c} do
    default = fn -> flunk("unexpected default") end
    h = handler(:resolve, "one")
    RecordingCallback.script("one", {:ok, @data})
    assert {:ok, @data} = Dispatcher.resolve(runtime([h]), c, h.key, @data, default)
    assert_received {:called, _, _, _, _}
    RecordingCallback.script("one", {:ok, %{}})

    assert {:error, %{code: :invalid_return}} =
             Dispatcher.resolve(runtime([h]), c, h.key, @data, default)

    assert_received {:called, _, _, _, _}
    RecordingCallback.script("one", {:error, :veto})

    assert {:error, %{code: :rejected}} =
             Dispatcher.resolve(runtime([h]), c, h.key, @data, default)

    assert_received {:called, _, _, _, _}

    r =
      runtime([h],
        admission: {FakeAdmission, [%{h | owner: {:plugin, "p"}}]},
        activation: {FakeActivation, self()}
      )

    FakeActivation.enable(c.account_id, "p", ["one"])

    assert {:error, %{code: :ambiguous_override}} =
             Dispatcher.resolve(r, c, h.key, @data, default)

    refute_received {:called, _, _, _, _}
  end

  test "ordered current-value rule predicates, generation vector and revision checks", %{ctx: c} do
    p = %{handler(:filter, "discount", 50) | owner: {:plugin, "p"}}
    cap = {p.key, p.owner, p.id}
    b = FakeActivation.enable(c.account_id, "p", [p.id])
    template = %{handler(:filter, "predicate") | callback: FakeRules, capabilities: [cap]}

    late = %Rule{
      account_id: c.account_id,
      id: Ecto.UUID.generate(),
      revision: 1,
      priority: 50,
      action_id: template.id,
      bindings: [b],
      capabilities: [cap]
    }

    early = %{late | priority: -5, id: Ecto.UUID.generate()}
    state = %{actions: %{{p.key, template.id} => template}, rows: %{p.key => [late, early]}}

    r =
      runtime([handler(:filter, "host", 50)],
        rules: {FakeRules, state},
        admission: {FakeAdmission, [p]},
        activation: {FakeActivation, self()}
      )

    RecordingCallback.script("host", {:ok, %{"n" => 1000}})
    RecordingCallback.script("discount", fn _, %{"n" => n} -> {:ok, %{"n" => div(n * 9, 10)}} end)

    RecordingCallback.script("predicate", fn _, data ->
      if data["n"] == 900, do: {:ok, %{"n" => 901}}, else: {:ok, %{}}
    end)

    assert {:ok, %{"n" => 901}} = Dispatcher.filter(r, c, p.key, @data)
    pid = self()
    assert_received {:called, ^pid, %{rule: ^early}, @data, false}
    assert_received {:called, ^pid, %{binding: ^b}, %{"n" => 1000}, false}
    assert_received {:called, ^pid, %{rule: ^late}, %{"n" => 900}, false}
    FakeRules.invalidate(late)

    assert {:error, %{code: :stale_binding, handler_id: "predicate"}} =
             Dispatcher.filter(r, c, p.key, @data)

    assert_received {:called, _, %{rule: ^early}, _, _}
    refute_received {:called, _, %{rule: ^late}, _, _}
    FakeActivation.disable(c.account_id, "p")

    assert {:error, %{code: :stale_binding, handler_id: "predicate"}} =
             Dispatcher.filter(r, c, p.key, @data)

    refute_received {:called, _, %{rule: ^early}, _, _}
  end

  test "diagnostics never contain editable data, unknown strings, exceptions or vetoes", %{ctx: c} do
    ref = make_ref()
    events = for phase <- [:start, :stop, :exception], do: [:goodbase, :hooks, :dispatch, phase]
    :ok = :telemetry.attach_many(ref, events, &__MODULE__.record/4, self())
    on_exit(fn -> :telemetry.detach(ref) end)
    r = runtime([handler(:check, "guard")])
    c = %{c | correlation_id: "trace"}
    RecordingCallback.script("guard", {:error, "sensitive"})
    Dispatcher.check(r, c, "test.check", @data)
    Dispatcher.check(r, c, "sensitive", @data)
    RecordingCallback.script("guard", fn _, _ -> raise "sensitive" end)
    assert_raise RuntimeError, fn -> Dispatcher.check(r, c, "test.check", @data) end

    for outcome <- [:rejected, :unknown_hook, :exception] do
      assert_received {:diagnostic, :start, _, start}
      assert_received {:diagnostic, phase, %{duration: duration}, %{outcome: ^outcome} = meta}
      assert phase == if(outcome == :exception, do: :exception, else: :stop)
      assert duration >= 0
      assert Map.delete(meta, :outcome) == start

      expected =
        if outcome == :unknown_hook,
          do: %{key: :unknown, kind: :check},
          else: %{
            key: "test.check",
            kind: :check,
            account_id: c.account_id,
            correlation_id: "trace"
          }

      assert start == expected
    end
  end

  def record([_, _, _, phase], measurements, meta, pid) when pid == self(),
    do: send(pid, {:diagnostic, phase, measurements, meta})

  def record(_, _, _, _), do: :ok
end
