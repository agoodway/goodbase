defmodule GoodBase.Issues.OtelTest do
  use GoodBase.DataCase, async: false

  require OpenTelemetry.Tracer, as: Tracer

  alias GoodBase.Issues
  alias GoodBase.Issues.LocalWriter
  alias GoodBase.Issues.Otel.{Config, Setup, TraceId}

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

  describe "Otel.Config" do
    test "defaults to disabled with [:goodbase, :repo] ecto prefix" do
      Application.delete_env(:goodbase_issues, :otel)
      config = Config.read()

      assert config.enabled == false
      assert config.service_name == nil
      assert config.ecto_repo_prefix == [:goodbase, :repo]
      assert config.phoenix == true
      assert config.liveview == true
      refute Config.enabled?(config)
    end

    test "enabled?/1 requires enabled: true and non-blank service_name" do
      Application.put_env(:goodbase_issues, :otel, enabled: true, service_name: "goodbase-prod")
      assert Config.enabled?(Config.read())

      Application.put_env(:goodbase_issues, :otel, enabled: true, service_name: "   ")
      refute Config.enabled?(Config.read())

      Application.put_env(:goodbase_issues, :otel, enabled: false, service_name: "goodbase-prod")
      refute Config.enabled?(Config.read())
    end

    test "falls back to defaults when :otel config is not a keyword list" do
      Application.put_env(:goodbase_issues, :otel, :invalid)
      config = Config.read()
      assert config.enabled == false
      assert config.ecto_repo_prefix == [:goodbase, :repo]
    end
  end

  describe "Otel.TraceId" do
    test "formats positive integer trace IDs as 32-char lowercase hex" do
      assert TraceId.format(1) == "00000000000000000000000000000001"
      assert TraceId.format(0xABCDEF) == "00000000000000000000000000abcdef"
      assert TraceId.format(0) == nil
      assert TraceId.format(-5) == nil
      assert TraceId.format("abc") == nil
    end

    test "extracts trace_id inside an active span and returns nil outside" do
      assert TraceId.from_span_context() == nil

      trace_id =
        Tracer.with_span "issues.test.span" do
          TraceId.from_span_context()
        end

      assert is_binary(trace_id)
      assert byte_size(trace_id) == 32
      assert trace_id =~ ~r/^[0-9a-f]{32}$/
    end
  end

  describe "Otel.Setup" do
    test "returns :ok when all auto-instrumentation options are disabled" do
      assert :ok ==
               Setup.setup_auto_instrumentation(%{
                 phoenix: false,
                 liveview: false,
                 ecto_repo_prefix: nil
               })
    end
  end

  describe "trace_id propagation on captured errors" do
    test "automatically records active span trace_id locally and in cloud payloads" do
      test_pid = self()

      Req.Test.stub(GoodBase.Issues.OtelCloudStub, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:cloud_payload, Jason.decode!(body)})
        Req.Test.json(conn, %{"data" => %{"id" => "err-1"}})
      end)

      Application.put_env(:goodbase_issues, :local_enabled, true)
      Application.put_env(:goodbase_issues, :cloud_enabled, true)
      Application.put_env(:goodbase_issues, :async, false)
      Application.put_env(:goodbase_issues, :api_url, "https://goodissues.test")
      Application.put_env(:goodbase_issues, :api_key, "sk_test_123")
      Application.put_env(:goodbase_issues, :project_id, "proj-uuid-1")

      Application.put_env(:goodbase_issues, :req_options,
        plug: {Req.Test, GoodBase.Issues.OtelCloudStub}
      )

      start_supervised!(LocalWriter)

      active_trace_id =
        Tracer.with_span "issues.error.propagation" do
          tid = TraceId.from_span_context()
          :ok = Issues.report(%RuntimeError{message: "traced failure"}, [])
          tid
        end

      :ok = LocalWriter.flush()

      assert [error] = Issues.list_errors()
      assert [occ] = Issues.list_occurrences(error.id)
      assert occ.trace_id == active_trace_id

      assert_receive {:cloud_payload, payload}
      assert payload["trace_id"] == active_trace_id
    end
  end
end
