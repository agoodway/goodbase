defmodule GoodBase.Issues.CloudAndRetentionTest do
  use GoodBase.DataCase, async: false

  alias GoodBase.Issues
  alias GoodBase.Issues.{CloudForwarder, LocalWriter, Retention}

  setup do
    original = Application.get_all_env(:goodbase_issues)

    on_exit(fn ->
      for {key, _val} <- Application.get_all_env(:goodbase_issues) do
        Application.delete_env(:goodbase_issues, key)
      end

      for {key, val} <- original do
        Application.put_env(:goodbase_issues, key, val)
      end
    end)

    :ok
  end

  describe "GoodIssues Cloud forwarding" do
    test "forwards scrubbed payload via GoodissuesEx even when local storage is disabled" do
      test_pid = self()

      Req.Test.stub(GoodBase.Issues.CloudStub, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:cloud_request, conn.request_path, conn.req_headers, Jason.decode!(body)})
        Req.Test.json(conn, %{"data" => %{"id" => "err-cloud-1"}})
      end)

      Application.put_env(:goodbase_issues, :local_enabled, false)
      Application.put_env(:goodbase_issues, :cloud_enabled, true)
      Application.put_env(:goodbase_issues, :async, false)
      Application.put_env(:goodbase_issues, :api_url, "https://goodissues.test")
      Application.put_env(:goodbase_issues, :api_key, "sk_test_123")
      Application.put_env(:goodbase_issues, :project_id, "proj-uuid-1")

      Application.put_env(:goodbase_issues, :req_options,
        plug: {Req.Test, GoodBase.Issues.CloudStub}
      )

      stack = [{MyApp.Sync, :run, 1, [file: ~c"lib/my_app/sync.ex", line: 77]}]

      :ok =
        Issues.report(%RuntimeError{message: "db unreachable"}, stack,
          context: %{"secret_token" => "topsecret", "step" => "import"},
          trace_id: String.duplicate("a", 32)
        )

      assert_receive {:cloud_request, "/api/v1/errors", headers, body}
      assert {"authorization", "Bearer sk_test_123"} in headers
      assert body["project_id"] == "proj-uuid-1"
      assert body["kind"] == "RuntimeError"
      assert body["source_function"] == "MyApp.Sync.run/1"
      assert body["source_line"] == "lib/my_app/sync.ex:77"
      assert String.length(body["fingerprint"]) == 64
      assert body["context"] == %{"secret_token" => "[FILTERED]", "step" => "import"}
      assert body["trace_id"] == String.duplicate("a", 32)
      assert Issues.list_errors() == []
    end

    test "does not attempt HTTP calls when cloud credentials are unset" do
      test_pid = self()

      Req.Test.stub(GoodBase.Issues.CloudUnsetStub, fn conn ->
        send(test_pid, :cloud_called)
        Req.Test.json(conn, %{"data" => %{"id" => "unexpected"}})
      end)

      Application.put_env(:goodbase_issues, :local_enabled, true)
      Application.put_env(:goodbase_issues, :cloud_enabled, true)
      Application.put_env(:goodbase_issues, :async, false)
      Application.delete_env(:goodbase_issues, :api_url)
      Application.delete_env(:goodbase_issues, :api_key)
      Application.delete_env(:goodbase_issues, :project_id)

      Application.put_env(:goodbase_issues, :req_options,
        plug: {Req.Test, GoodBase.Issues.CloudUnsetStub}
      )

      start_supervised!(LocalWriter)

      :ok = Issues.report_message("local only error")
      :ok = LocalWriter.flush()

      refute_receive :cloud_called
      assert [_error] = Issues.list_errors()
    end

    test "skips cloud forwarding for muted fingerprints via ETS cache and resumes when unmuted" do
      test_pid = self()

      Req.Test.stub(GoodBase.Issues.CloudMuteStub, fn conn ->
        send(test_pid, :cloud_called)
        Req.Test.json(conn, %{"data" => %{"id" => "err-cloud-muted-test"}})
      end)

      Application.put_env(:goodbase_issues, :local_enabled, false)
      Application.put_env(:goodbase_issues, :cloud_enabled, true)
      Application.put_env(:goodbase_issues, :async, false)
      Application.put_env(:goodbase_issues, :api_url, "https://goodissues.test")
      Application.put_env(:goodbase_issues, :api_key, "sk_test_123")
      Application.put_env(:goodbase_issues, :project_id, "proj-uuid-1")

      Application.put_env(:goodbase_issues, :req_options,
        plug: {Req.Test, GoodBase.Issues.CloudMuteStub}
      )

      fp = String.duplicate("c", 64)

      {:ok, {error, _occ}} =
        LocalWriter.record_sync(%GoodBase.Issues.Event{
          source: "server",
          kind: "RuntimeError",
          reason: "noisy failure",
          fingerprint: fp,
          occurred_at: DateTime.utc_now()
        })

      on_exit(fn -> CloudForwarder.set_muted(fp, false) end)

      event = %GoodBase.Issues.Event{
        source: "server",
        kind: "RuntimeError",
        reason: "noisy failure",
        fingerprint: fp,
        occurred_at: DateTime.utc_now()
      }

      assert :ok = CloudForwarder.forward(event)
      assert_receive :cloud_called

      assert {:ok, %{muted: true} = muted_error} = Issues.set_muted(error, true)
      assert CloudForwarder.muted?(fp)
      assert :muted = CloudForwarder.forward(event)
      refute_receive :cloud_called

      # Reloading muted set from Postgres preserves the muted fingerprint in ETS.
      CloudForwarder.set_muted(fp, false)
      refute CloudForwarder.muted?(fp)
      assert :ok = CloudForwarder.reload_muted()
      assert CloudForwarder.muted?(fp)

      assert {:ok, %{muted: false}} = Issues.set_muted(muted_error, false)
      refute CloudForwarder.muted?(fp)
      assert :ok = CloudForwarder.forward(event)
      assert_receive :cloud_called
    end
  end

  describe "retention pruning" do
    test "deletes expired occurrences and orphaned errors while keeping recent ones" do
      now = ~U[2026-12-10 12:00:00.000000Z]
      old_at = DateTime.add(now, -45, :day)
      recent_at = DateTime.add(now, -2, :day)

      {:ok, {old_err, _}} =
        LocalWriter.record_sync(%GoodBase.Issues.Event{
          source: "server",
          kind: "OldError",
          reason: "expired",
          fingerprint: String.duplicate("1", 64),
          occurred_at: old_at
        })

      {:ok, _muted} = Issues.set_muted(old_err, true)
      assert CloudForwarder.muted?(old_err.fingerprint)

      # Error with one expired occurrence and one recent occurrence: error survives.
      {:ok, {mixed_err, _}} =
        LocalWriter.record_sync(%GoodBase.Issues.Event{
          source: "server",
          kind: "MixedError",
          reason: "old occ",
          fingerprint: String.duplicate("2", 64),
          occurred_at: old_at
        })

      mixed_id = mixed_err.id

      {:ok, {%{id: ^mixed_id}, recent_occ}} =
        LocalWriter.record_sync(%GoodBase.Issues.Event{
          source: "server",
          kind: "MixedError",
          reason: "recent occ",
          fingerprint: String.duplicate("2", 64),
          occurred_at: recent_at
        })

      result = Retention.run(now: now, retention_days: 30)
      assert result == %{deleted_occurrences: 2, deleted_errors: 1}

      assert {:error, :not_found} = Issues.get_error(old_err.id)
      refute CloudForwarder.muted?(old_err.fingerprint)
      assert {:ok, _} = Issues.get_error(mixed_err.id)
      assert [remaining] = Issues.list_occurrences(mixed_err.id)
      assert remaining.id == recent_occ.id
    end
  end

  describe "LiveDashboard telemetry metrics" do
    test "registers GoodBase.Issues.Metrics with GoodBaseWeb.Telemetry" do
      names = GoodBaseWeb.Telemetry.metrics() |> Enum.map(& &1.name)
      assert [:goodbase_issues, :local, :dropped, :count] in names
      assert [:goodbase_issues, :cloud, :muted, :count] in names
      assert [:goodbase_issues, :retention, :deleted_errors] in names
    end
  end

  describe "release migrations discovery" do
    test "includes goodbase_issues priv/repo/migrations" do
      issues_migrations = Path.join(:code.priv_dir(:goodbase_issues), "repo/migrations")
      assert issues_migrations in GoodBase.Release.migration_paths(GoodBase.Repo)
    end
  end
end
