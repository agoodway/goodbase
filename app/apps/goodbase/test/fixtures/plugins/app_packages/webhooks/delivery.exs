defmodule WebhookProof.Sink do
  use GoodBase.Webhooks.Inbound.Handler, key: "local_sink", name: "Local sink"

  @impl true
  def handle_event(event) do
    send(WebhookProof, {:delivered, event.id})
    if event.external_id == "retry", do: {:error, "retry"}, else: :ok
  end
end

defmodule WebhookProof do
  import ExUnit.Assertions
  alias GoodBase.Accounts.Scope
  alias GoodBase.Plugins.{Host, Runtime}
  alias GoodBase.Repo
  alias GoodBase.Webhooks.{Inbound, Signature, Workers}
  alias GoodBase.Webhooks.Inbound.{Event, ProcessJob}
  alias GoodBaseWeb.WebhookReceiver
  alias PgFlow.WorkerSupervisor

  @id "goodbase.webhooks"
  @jobs GoodBase.Webhooks.Supervisor.jobs()

  def prepare do
    opts = Application.fetch_env!(:goodbase, Repo)
    Application.put_env(:goodbase, Repo, Keyword.put(opts, :pool, DBConnection.ConnectionPool))
    :ok = Supervisor.terminate_child(GoodBase.Supervisor, Repo)
    {:ok, _} = Supervisor.restart_child(GoodBase.Supervisor, Repo)
    Process.register(self(), __MODULE__)
    Application.put_env(:goodbase_webhooks, Inbound, handlers: [WebhookProof.Sink])
    assert {:ok, %{@id => :active}} = Host.sync()
    await(fn -> Enum.all?(@jobs, &WorkerSupervisor.find_worker/1) end)
  end

  def run(observe) do
    prepare()
    admin = Scope.for_user(GoodBase.AccountsFixtures.superadmin_fixture())
    restart_twice()
    report = observe.()

    assert {:ok, endpoint} =
             Inbound.create_endpoint(admin, %{"name" => "Local", "handler" => "local_sink"})

    assert is_nil(endpoint.plugin_id)
    assert %{"id" => id} = receive_event(endpoint, "once")
    assert %{"status" => "duplicate"} = receive_event(endpoint, "once")
    assert_receive {:delivered, ^id}, 10_000
    await(fn -> Repo.get!(Event, id).status == :processed end)
    assert %{plugin_id: nil, attempt_count: 1} = Repo.get!(Event, id)
    assert %{"skipped" => 1} = ProcessJob.perform(%{"ids" => [id]}, %{})
    refute_received {:delivered, ^id}

    assert %{"id" => retry} = receive_event(endpoint, "retry")
    assert_receive {:delivered, ^retry}, 10_000
    await(fn -> Repo.get!(Event, retry).attempt_count == 1 end)
    assert %{status: :pending, plugin_id: nil} = Repo.get!(Event, retry)
    assert {:ok, _} = Host.disable(admin, @id, Host.installation(@id).revision)

    assert_raise RuntimeError, "PgFlow plugin authority unavailable", fn ->
      ProcessJob.perform(%{"ids" => [retry]}, %{})
    end

    assert %{status: 503} =
             WebhookReceiver.call(
               Plug.Test.conn(:post, "/webhooks/in/#{endpoint.token}", "{}"),
               []
             )

    assert :disabled = GoodBase.PgFlow.start_plugin_worker(@id, "webhooks", ProcessJob)
    await(fn -> Enum.all?(@jobs, &is_nil(WorkerSupervisor.find_worker(&1))) end)
    refute_received {:delivered, ^retry}
    assert Repo.get!(Event, retry).attempt_count == 1
    IO.puts("Signed host delivery, duplicate suppression, restart and revoked retry passed")
    report
  end

  defp restart_twice do
    for _ <- 1..2 do
      before = Enum.map(@jobs, &WorkerSupervisor.find_worker/1)

      restart(Workers)
      restart(GoodBase.Webhooks.Supervisor)

      assert before == Enum.map(@jobs, &WorkerSupervisor.find_worker/1)
      events = GoodBase.DebugLog.Registry.capture()
      assert Enum.count(events, &(&1 == [:goodbase_webhooks, :inbound, :received])) == 1
    end
  end

  defp restart(owner) do
    pid = Process.whereis(owner)
    Process.exit(pid, :kill)

    await(fn ->
      is_pid(Process.whereis(owner)) and Process.whereis(owner) != pid and Runtime.ready?()
    end)
  end

  defp receive_event(endpoint, id) do
    body = Jason.encode!(%{id: id, type: "fixture"})
    ts = System.system_time(:second)
    signature = Signature.header([endpoint.secret], id, ts, body)

    conn =
      Plug.Test.conn(:post, "/webhooks/in/#{endpoint.token}", body)
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("webhook-id", id)
      |> Plug.Conn.put_req_header("webhook-timestamp", to_string(ts))
      |> Plug.Conn.put_req_header("webhook-signature", signature)
      |> GoodBaseWeb.WebhookReceiver.call([])

    assert conn.status == 200
    Jason.decode!(conn.resp_body)
  end

  def await(fun, attempts \\ 200)
  def await(fun, 0), do: assert(fun.())

  def await(fun, attempts) do
    unless fun.() do
      Process.sleep(50)
      await(fun, attempts - 1)
    end
  end
end
