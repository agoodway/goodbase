if Code.ensure_loaded?(GoodBase.Observability.Collector) do
  defmodule GoodBase.Runtime.Production.BreakerPageTest do
    use GoodBaseWeb.ConnCase, async: false

    import Phoenix.LiveViewTest

    alias GoodBase.{Accounts, AccountsFixtures}
    alias GoodBase.Observability.Collector, as: Observability
    alias GoodBase.Runtime.Fixtures
    alias GoodBase.Runtime.Production.{Collector, EventBuffer, Policy, TenantGrant}

    @second 1_000_000_000
    @memory_limit 32 * 1024 * 1024

    setup :register_and_log_in_user

    setup %{user: user} do
      account = AccountsFixtures.account_fixture()
      AccountsFixtures.account_user_fixture(user, account, :admin)
      {fixture, []} = Code.eval_file("../../../fixtures/production/scenario_helper.exs", __DIR__)
      now = DateTime.utc_now()

      config = %{
        id: account.id,
        aliases: %{{"GoodBaseWeb.AccountUserFormComponent", "save"} => "members.add"},
        capture_units: ["members.add"],
        rules: []
      }

      {:ok, policy} =
        Policy.parse(
          Keyword.merge(fixture.policy, accounts: [config], deployment: Ecto.UUID.generate())
        )

      boot = fixture.trigger.runtime_id

      %{pin: pin, buffer: buffer} =
        Fixtures.start_production!(policy, runtime_id: boot, collector: false)

      # Observability counts whole seconds and freezes a minute only when told to.
      seconds = :atomics.new(1, signed: true)
      :atomics.put(seconds, 1, div(System.system_time(:second), 60) * 60)
      metrics_clock = fn -> :atomics.get(seconds, 1) end
      start_supervised!({Observability, clock: metrics_clock, monotonic: metrics_clock})

      # Runtime's breaker clock moves one nanosecond a call, and a window or the
      # cooldown passes only when the test moves it on.
      time = :atomics.new(1, [])
      clock = fn -> :atomics.add_get(time, 1, 1) end

      start_supervised!(
        {Collector, policy: policy, runtime_id: boot, buffer: buffer, clock: clock}
      )

      until = DateTime.add(now, 600)

      principal = %{
        hd(fixture.principals)
        | account_id: account.id,
          expires_at: until,
          window: %{issued_at: DateTime.add(now, -60), until: until}
      }

      request =
        TenantGrant.bind(
          %{
            deployment: pin.deployment,
            operation: :observations,
            reason: :verification,
            runtime_id: boot
          },
          principal
        )

      {:ok, grant} = TenantGrant.read(policy, pin, request, principal, now)

      %{
        account: account,
        buffer: buffer,
        grant: grant,
        time: time,
        seconds: seconds
      }
    end

    test "an open breaker keeps member invites working uncaptured until its probe recovers",
         c do
      save(c, "before@example.com")
      assert %{observations: [_], losses: losses} = page(c)
      assert losses == %{}

      # A real memory trip. The test clock skips the 60-second cooldown and the probe window.
      :sys.replace_state(c.buffer, &Map.put(&1, :pressure, :binary.copy(<<0>>, @memory_limit)))
      assert %{mode: :open, reason: :memory, trips: 1} = check(c, 0)
      :sys.replace_state(c.buffer, &Map.delete(&1, :pressure))
      :erlang.garbage_collect(c.buffer)
      assert %{mode: :open} = check(c, 0)
      suppressed = Collector.status().suppressed_events

      for email <- ~w(open-1@example.com open-2@example.com), do: save(c, email)
      assert %{observations: [_], losses: %{overload: 2}} = page(c)
      assert Collector.status().suppressed_events > suppressed

      assert %{mode: :probe} = check(c, 60)
      # A probe admits every other root of an account.
      for email <- ~w(probe-1@example.com probe-2@example.com), do: save(c, email)
      assert %{observations: [_, _], losses: %{overload: 2, sampling: 1}} = page(c)

      assert %{mode: :closed, trips: 1, last_window: %{roots: 1, verdict: :below}} =
               check(c, 10)

      save(c, "after@example.com")
      assert %{observations: [_, _, _]} = page(c)

      # Observability counted every save, whatever Runtime's breaker did.
      assert invites(c) == %{"success" => 6}
    end

    # Each save opens the members page, submits the real form and leaves a member behind.
    defp save(c, email) do
      {:ok, view, _} = live(c.conn, "/dashboard/accounts/#{c.account.slug}/users/new")
      render_submit(element(view, "#account-user-form"), %{"email" => email})
      refute has_element?(view, "#account-user-form")
      user = Accounts.get_user_by_email(email)
      assert user && Accounts.get_account_user(user, c.account)
    end

    defp page(c) do
      assert {:ok, page} = EventBuffer.list(c.buffer, c.grant)
      for row <- page.observations, do: assert(row.action == "members.add")
      page
    end

    # The status call queues behind :check, so it replies with the checked breaker.
    defp check(c, seconds) do
      :atomics.add(c.time, 1, seconds * @second)
      send(Collector, :check)
      Collector.status()
    end

    defp invites(c) do
      :atomics.add(c.seconds, 1, 60)
      :ok = Observability.tick()

      Enum.reduce(
        checkouts(),
        %{},
        &Map.update(&2, &1.outcome, &1.count, fn n -> n + &1.count end)
      )
    end

    defp checkouts do
      case Observability.checkout() do
        {:ok, batch, _} ->
          :ok = Observability.ack(batch.batch_id)
          rows = for %{subject: "members.invite"} = row <- batch.rows, row.count > 0, do: row
          rows ++ checkouts()

        :empty ->
          []
      end
    end
  end
end
