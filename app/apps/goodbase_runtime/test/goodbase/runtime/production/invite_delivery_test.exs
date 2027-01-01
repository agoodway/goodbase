defmodule GoodBase.Runtime.Production.InviteDeliveryTest do
  use GoodBaseWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias GoodBase.{AccountsFixtures, Instrumentation, Repo}
  alias GoodBase.Runtime.Fixtures
  alias GoodBase.Runtime.Production.{Links, Policy}
  alias GoodBase.Runtime.Production.Storage.{Incident, IncidentLink}

  @email "private@example.com"
  @aliases %{{"GoodBaseWeb.AccountUserFormComponent", "save"} => "members.add"}

  setup :register_and_log_in_user

  setup %{user: user} do
    accounts =
      for _ <- 1..2 do
        account = AccountsFixtures.account_fixture()
        AccountsFixtures.account_user_fixture(user, account, :admin)
        account
      end

    ref = make_ref()
    :ok = :telemetry.attach(ref, [:goodbase, :operation, :start], &__MODULE__.delay/4, nil)
    on_exit(fn -> :telemetry.detach(ref) end)
    %{accounts: accounts}
  end

  # Core starts its monotonic timer after dispatching start to subscribers.
  def delay(_, _, %{name: "members.invite"}, _), do: Process.sleep(260)
  def delay(_, _, _, _), do: :ok

  test "a linked rule still captures the invitation when no sink is installed", c do
    boot(c, nil, %{link: :local_performance})
    incident = save(c, hd(c.accounts))
    assert %{state: :unavailable, attempts: 0, external_id: nil} = link(incident)
  end

  if Code.ensure_loaded?(Module.concat(["GoodBase", "Issues", "IncidentLinkFixture"])) do
    alias GoodBase.TestEnv

    @fixture Module.concat(["GoodBase", "Issues", "IncidentLinkFixture"])
    @issues Module.concat(["GoodBase", "Issues"])
    @sink Module.concat(["GoodBase", "Issues", "IncidentSink"])
    @capture Module.concat(["GoodBase", "Issues", "TelemetryCapture"])
    @error Module.concat(["GoodBase", "Issues", "Error"])
    @occurrence Module.concat(["GoodBase", "Issues", "Occurrence"])

    describe "configured Issues sink" do
      setup do
        sinks = Application.fetch_env!(:goodbase_runtime, :extra_runtime_incident_sinks)
        assert sinks[:local] == @sink
        :ok
      end

      test "each slow invitation links to one occurrence and delivery retries reuse it", c do
        local = @fixture.local()
        boot(c, @sink, %{link: :local_performance})

        linked =
          for account <- c.accounts do
            incident = save(c, account)
            id = await_link(incident)
            assert [^id] = local.ids.(account.id)
            {incident, id}
          end

        for {incident, id} <- linked do
          # Lose only Runtime's record of the attachment, so delivery must call the sink again.
          incident
          |> link()
          |> Ecto.Changeset.change(
            state: :pending,
            external_id: nil,
            attempts: 0,
            due_at: incident.sealed_at
          )
          |> Repo.update!()

          Links.wake(incident.deployment)
          assert await_link(incident) == id
          assert %{attempts: 1} = link(incident)
          assert [^id] = local.ids.(incident.account_id)
          assert :ok = Links.reverse_lookup(tenant(incident), id)
        end

        assert [
                 %{kind: "RuntimeSlowLiveView", occurrence_count: 1},
                 %{kind: "RuntimeSlowLiveView", occurrence_count: 1}
               ] = Repo.all(@error)
      end

      test "the private summary reaches neither the sink nor cloud", c do
        cloud()
        @fixture.local()
        start_supervised!({@capture, attach_logger: false})
        trace_attach()
        boot(c, @sink, %{link: :local_performance})
        incident = save(c, hd(c.accounts))
        id = await_link(incident)

        assert_receive {:trace, _, :call, {@sink, :attach, [tenant, request]}}, 1000
        assert tenant == tenant(incident)

        assert request == %{
                 incident_id: incident.id,
                 rule_id: "slow",
                 triggered_at: incident.triggered_at,
                 target: {:local_performance, "members.add"}
               }

        occurrence = Repo.get!(@occurrence, id)
        assert occurrence.context == %{}
        assert occurrence.breadcrumbs == []
        assert occurrence.stacktrace == %{"lines" => []}
        assert occurrence.inserted_at == incident.triggered_at

        # The control report proves that the cloud transport was live for the whole save.
        @issues.report_message("cloud control")
        assert_receive {:cloud, %{"reason" => "cloud control"} = control}
        refute_received {:cloud, _}

        stored = inspect({request, control, Repo.all(@error), occurrence}, limit: :infinity)

        for private <- [
              "members.invite",
              "completed_at",
              "build_id",
              incident.evidence["operation"]["completed_at"],
              incident.evidence["operation"]["build_id"],
              @email
            ] do
          refute stored =~ private
        end
      end

      test "a rule without a link stays off while the sink is available", c do
        local = @fixture.local()
        trace_attach()
        boot(c, @sink, %{})
        [account | _] = c.accounts
        incident = save(c, account)
        assert incident.link == :off
        assert [:local_performance] = @sink.capabilities(tenant(incident))
        Links.wake(incident.deployment)
        assert poll(fn -> if is_nil(:sys.get_state(Links).task), do: :idle end) == :idle
        assert %{state: :off, attempts: 0, external_id: nil, due_at: nil} = link(incident)
        assert [] = local.ids.(account.id)
        refute_received {:trace, _, :call, _}
      end

      test "disabled Issues leaves capture intact and delivers nothing", c do
        local = @fixture.local()
        TestEnv.put_env_on_exit(:goodbase_issues, :local_enabled, false)
        boot(c, @sink, %{link: :local_performance})
        [account | _] = c.accounts
        incident = save(c, account)
        assert %{state: :unavailable, attempts: 0, external_id: nil} = link(incident)
        assert [] = local.ids.(account.id)
      end
    end

    defp cloud do
      owner = self()

      plug = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(owner, {:cloud, Jason.decode!(body)})

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(200, ~s({"data":{"id":"test"}}))
      end

      for {key, value} <- [
            cloud_enabled: true,
            async: false,
            api_url: "https://goodissues.test",
            api_key: "test",
            project_id: "test",
            req_options: [plug: plug]
          ] do
        TestEnv.put_env_on_exit(:goodbase_issues, key, value)
      end
    end

    # Tracing observes the arguments without replacing the configured adapter.
    defp trace_attach do
      Code.ensure_loaded!(@sink)
      :erlang.trace_pattern({@sink, :attach, 2}, true, [])
      :erlang.trace(:new_processes, true, [:call])
      on_exit(fn -> :erlang.trace_pattern({@sink, :attach, 2}, false, []) end)
    end

    defp await_link(incident) do
      assert {:linked, id} =
               poll(fn ->
                 status = Links.status(tenant(incident), incident.id)
                 if status != :pending, do: status
               end)

      id
    end

    defp tenant(incident), do: Map.take(incident, [:deployment, :account_id])
  end

  defp boot(c, sink, link) do
    rule =
      Map.merge(
        %{id: "slow", kind: :slow_liveview, action: "members.add", threshold_ms: 250},
        link
      )

    accounts =
      for account <- c.accounts do
        %{
          id: account.id,
          aliases: @aliases,
          capture_units: ["members.add"],
          rules: [rule]
        }
      end

    {:ok, policy} =
      Policy.parse(
        enabled: true,
        deployment: Ecto.UUID.generate(),
        policy_version: 1,
        accounts: accounts
      )

    Fixtures.start_production!(policy, sink: sink, release_id: "operator-release")
  end

  defp save(c, account) do
    {:ok, view, _} = live(c.conn, "/dashboard/accounts/#{account.slug}/users/new")
    render_submit(element(view, "#account-user-form"), %{"email" => @email})
    incident = poll(fn -> Repo.get_by(Incident, account_id: account.id, state: :sealed) end)
    build = Instrumentation.build_id()

    assert %Incident{
             projection: "prod-operation-v1",
             evidence: %{
               "operation" => %{
                 "status" => "complete",
                 "name" => "members.invite",
                 "outcome" => "success",
                 "build_id" => ^build
               }
             }
           } = incident

    incident
  end

  defp link(incident), do: Repo.get!(IncidentLink, incident.id)

  defp poll(fun, attempts \\ 200) do
    case fun.() do
      nil when attempts > 0 ->
        Process.sleep(10)
        poll(fun, attempts - 1)

      result ->
        result
    end
  end
end
