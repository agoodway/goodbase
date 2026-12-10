defmodule GoodBase.Issues.CaptureAndDedupTest do
  use GoodBase.DataCase, async: false

  alias GoodBase.Issues
  alias GoodBase.Issues.{LocalWriter, LoggerHandler, TelemetryCapture}

  setup do
    original = Application.get_all_env(:goodbase_issues)

    Application.put_env(:goodbase_issues, :local_enabled, true)
    Application.put_env(:goodbase_issues, :cloud_enabled, false)

    start_supervised!(LocalWriter)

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

  describe "manual reporting and deduplication" do
    test "groups repeated exceptions by fingerprint, reopens resolved, respects muted" do
      stack = [{MyApp.Billing, :charge, 2, [file: ~c"lib/my_app/billing.ex", line: 42]}]

      :ok =
        Issues.report(
          %RuntimeError{message: "stripe failed for Bearer secret_abc123"},
          stack,
          context: %{
            "api_key" => "sk_live_secret",
            "nested" => %{"refresh_token" => "tok_123", "invoice_id" => "inv_9"}
          },
          breadcrumbs: ["POST /checkout?token=abc"],
          correlation_id: "req-123"
        )

      :ok = LocalWriter.flush()

      assert [error] = Issues.list_errors()
      assert error.source == "server"
      assert error.kind == "RuntimeError"
      assert error.source_function == "MyApp.Billing.charge/2"
      assert error.source_line == "lib/my_app/billing.ex:42"
      assert error.occurrence_count == 1
      assert error.status == "unresolved"
      assert error.reason =~ "Bearer [FILTERED]"
      refute error.reason =~ "secret_abc123"

      assert [occ] = Issues.list_occurrences(error.id)
      assert occ.correlation_id == "req-123"
      assert occ.context["api_key"] == "[FILTERED]"
      assert occ.context["nested"]["refresh_token"] == "[FILTERED]"
      assert occ.context["nested"]["invoice_id"] == "inv_9"
      assert occ.breadcrumbs == ["POST /checkout?token=[FILTERED]"]

      # Resolve, then report the same error again -> reopens and increments count.
      {:ok, resolved} = Issues.resolve_error(error)
      assert resolved.status == "resolved"

      :ok = Issues.report(%RuntimeError{message: "second failure"}, stack)
      :ok = LocalWriter.flush()

      assert [reopened] = Issues.list_errors()
      assert reopened.id == error.id
      assert reopened.occurrence_count == 2
      assert reopened.status == "unresolved"

      # Resolve and mute -> stays resolved on new occurrence.
      {:ok, resolved_again} = Issues.resolve_error(reopened)
      {:ok, muted} = Issues.set_muted(resolved_again, true)
      assert muted.muted

      :ok = Issues.report(%RuntimeError{message: "third failure"}, stack)
      :ok = LocalWriter.flush()

      assert [still_resolved] = Issues.list_errors()
      assert still_resolved.occurrence_count == 3
      assert still_resolved.status == "resolved"
    end

    test "report_message/2 stores a message error" do
      :ok =
        Issues.report_message("webhook signature mismatch", context: %{"provider" => "stripe"})

      :ok = LocalWriter.flush()

      assert [error] = Issues.list_errors()
      assert error.kind == "message"
      assert error.reason == "webhook signature mismatch"
    end
  end

  describe "TelemetryCapture and LoggerHandler" do
    test "captures Phoenix 500, ignores 404, strips frame args, and dedups LoggerHandler" do
      start_supervised!({TelemetryCapture, attach_logger: false})

      stack_with_args = [
        {MyAppWeb.OrderController, :create, [%{"password" => "hunter2"}],
         [file: ~c"lib/my_app_web/order_controller.ex", line: 18]}
      ]

      exception = %ArgumentError{message: "bad order"}

      # 404 should be ignored.
      :telemetry.execute(
        [:phoenix, :router_dispatch, :exception],
        %{duration: 100},
        %{
          kind: :error,
          reason: %GoodBaseWeb.NotFoundError{},
          stacktrace: stack_with_args,
          route: "/missing"
        }
      )

      Application.put_env(:goodbase_issues, :filter_parameters, ["ssn"])

      # 500 wrapped in Plug.Conn.WrapperError should be captured.
      conn =
        Plug.Test.conn(
          :post,
          "/orders?page=2&token=secret123&client_secret=cs_9&code_verifier=cv_8&customer_ssn=123-45-6789",
          %{
            "password" => "hunter2",
            "item" => "widget"
          }
        )
        |> Plug.Conn.put_req_header("x-request-id", "req-phoenix-1")
        |> Plug.Conn.put_req_header("user-agent", "Mozilla/5.0 Test")
        |> Plug.Conn.put_req_header("referer", "https://app.example.com/cart?secret=abc")
        |> Plug.Conn.put_req_header("x-forwarded-for", "198.51.100.77")

      wrapper = %Plug.Conn.WrapperError{
        conn: conn,
        kind: :error,
        reason: exception,
        stack: stack_with_args
      }

      :telemetry.execute(
        [:phoenix, :router_dispatch, :exception],
        %{duration: 100},
        %{
          kind: :error,
          reason: wrapper,
          stacktrace: [],
          route: "/orders",
          plug: MyAppWeb.OrderController,
          plug_opts: :create
        }
      )

      # Follow-up Logger crash report for the exact same pid + crash should be deduped.
      LoggerHandler.log(
        %{
          level: :error,
          msg: {:string, "crash"},
          meta: %{pid: self(), crash_reason: {wrapper, []}}
        },
        %{}
      )

      :ok = LocalWriter.flush()

      assert [error] = Issues.list_errors()
      assert error.kind == "ArgumentError"
      assert error.occurrence_count == 1
      assert error.source_function == "MyAppWeb.OrderController.create/1"

      assert [occ] = Issues.list_occurrences(error.id)
      assert occ.correlation_id == "req-phoenix-1"
      assert occ.context["params"]["password"] == "[FILTERED]"
      assert occ.context["params"]["item"] == "widget"

      assert occ.context["query_string"] ==
               "page=2&token=[FILTERED]&client_secret=[FILTERED]&code_verifier=[FILTERED]&customer_ssn=[FILTERED]"

      assert occ.context["remote_ip"] == "198.51.100.77"
      assert occ.context["user_agent"] == "Mozilla/5.0 Test"
      assert occ.context["referer"] == "https://app.example.com/cart"
      assert occ.context["plug"] == "MyAppWeb.OrderController"
      assert occ.context["plug_opts"] == ":create"
      assert is_binary(occ.context["node"])
      assert [%{"arity" => 1, "function" => "create"}] = occ.stacktrace["lines"]
    end

    test "captures LiveView handle_event params, action, uri, and socket_id" do
      start_supervised!({TelemetryCapture, attach_logger: false})

      stack = [
        {MyAppWeb.BillingLive, :handle_event, 3,
         [file: ~c"lib/my_app_web/billing_live.ex", line: 77]}
      ]

      :telemetry.execute(
        [:phoenix, :live_view, :handle_event, :exception],
        %{duration: 120},
        %{
          kind: :error,
          reason: %RuntimeError{message: "card declined"},
          stacktrace: stack,
          event: "submit_payment",
          params: %{"amount" => "4900", "card_token" => "tok_secret"},
          uri: "https://app.example.com/billing?code=oauth123",
          socket: %{
            id: "phx-F1234",
            view: MyAppWeb.BillingLive,
            assigns: %{live_action: :edit, current_scope: %{user: %{id: Ecto.UUID.generate()}}}
          }
        }
      )

      :ok = LocalWriter.flush()

      assert [error] = Issues.list_errors()
      assert [occ] = Issues.list_occurrences(error.id)
      assert occ.context["source"] == "live_view"
      assert occ.context["view"] == "MyAppWeb.BillingLive"
      assert occ.context["live_event"] == "submit_payment"
      assert occ.context["live_action"] == "edit"
      assert occ.context["socket_id"] == "phx-F1234"
      assert occ.context["uri"] == "https://app.example.com/billing"
      assert occ.context["params"]["amount"] == "4900"
      assert occ.context["params"]["card_token"] == "[FILTERED]"

      assert [%{"file" => "lib/my_app_web/billing_live.ex", "line" => 77}] =
               occ.stacktrace["lines"]
    end

    test "captures LiveView render and LiveComponent update exceptions with context" do
      start_supervised!({TelemetryCapture, attach_logger: false})

      render_stack = [
        {MyAppWeb.BillingLive, :render, 1, [file: ~c"lib/my_app_web/billing_live.ex", line: 91]}
      ]

      :telemetry.execute(
        [:phoenix, :live_view, :render, :exception],
        %{duration: 50},
        %{
          kind: :error,
          reason: %KeyError{key: :plan, term: %{}},
          stacktrace: render_stack,
          socket: %{
            id: "phx-render-1",
            view: MyAppWeb.BillingLive,
            assigns: %{live_action: :show}
          }
        }
      )

      component_stack = [
        {MyAppWeb.PlanCard, :update, 2, [file: ~c"lib/my_app_web/plan_card.ex", line: 22]}
      ]

      :telemetry.execute(
        [:phoenix, :live_component, :update, :exception],
        %{duration: 40},
        %{
          kind: :error,
          reason: %RuntimeError{message: "missing price"},
          stacktrace: component_stack,
          component: MyAppWeb.PlanCard,
          socket: %{
            id: "phx-comp-1",
            view: MyAppWeb.BillingLive,
            assigns: %{live_action: :show}
          }
        }
      )

      :ok = LocalWriter.flush()

      errors = Issues.list_errors()
      assert length(errors) == 2

      render_err = Enum.find(errors, &(&1.kind == "KeyError"))
      assert render_err.source_function == "MyAppWeb.BillingLive.render/1"
      assert [render_occ] = Issues.list_occurrences(render_err.id)
      assert render_occ.context["source"] == "live_view"
      assert render_occ.context["socket_id"] == "phx-render-1"

      comp_err = Enum.find(errors, &(&1.kind == "RuntimeError"))
      assert comp_err.source_function == "MyAppWeb.PlanCard.update/2"
      assert [comp_occ] = Issues.list_occurrences(comp_err.id)
      assert comp_occ.context["component"] == "MyAppWeb.PlanCard"
    end

    test "Fingerprint treats third-party Hex deps as non-app frames and respects :in_app_applications" do
      alias GoodBase.Issues.Fingerprint

      refute Fingerprint.in_app_frame?(%{application: "db_connection"})
      refute Fingerprint.in_app_frame?(%{application: "req"})
      refute Fingerprint.in_app_frame?(%{application: "pgflow"})
      assert Fingerprint.in_app_frame?(%{application: "my_product"})

      Application.put_env(:goodbase_issues, :in_app_applications, [:my_product])
      assert Fingerprint.in_app_frame?(%{application: "my_product"})
      refute Fingerprint.in_app_frame?(%{application: "other_dep"})
    end

    test "captures PgFlow task exceptions" do
      start_supervised!({TelemetryCapture, attach_logger: false})

      :telemetry.execute(
        [:pgflow, :worker, :task, :exception],
        %{duration: 50},
        %{
          worker_id: "w-1",
          flow_slug: "invoice_sync",
          run_id: "run-9",
          step_slug: "fetch_pdf",
          task_index: 0,
          reason: "HTTP 502 from upstream"
        }
      )

      :ok = LocalWriter.flush()

      assert [error] = Issues.list_errors()
      assert error.kind == "PgFlow.TaskError"
      assert error.source_function == "invoice_sync.fetch_pdf"
      assert error.reason == "HTTP 502 from upstream"
    end

    test "LoggerHandler captures throws and non-Phoenix crashes, and ignores GoodBase.Issues internals" do
      stack = [{MyApp.Worker, :handle_info, 2, [file: ~c"lib/my_app/worker.ex", line: 12]}]
      throw_stack = [{MyApp.Parser, :parse, 1, [file: ~c"lib/my_app/parser.ex", line: 34]}]

      # Internal module MFA log is ignored.
      LoggerHandler.log(
        %{
          level: :error,
          msg: {:string, "internal"},
          meta: %{
            pid: self(),
            mfa: {GoodBase.Issues.CloudForwarder, :send_now, 3},
            crash_reason: {%RuntimeError{message: "loop"}, stack}
          }
        },
        %{}
      )

      # Internal registered process crashing inside OTP/Ecto is ignored.
      LoggerHandler.log(
        %{
          level: :error,
          msg: {:string, "writer crashed"},
          meta: %{
            pid: self(),
            mfa: {:gen_server, :terminate, 7},
            registered_name: GoodBase.Issues.LocalWriter,
            crash_reason: {%RuntimeError{message: "db down"}, stack}
          }
        },
        %{}
      )

      # Crash attributed to :goodbase_issues application is ignored.
      LoggerHandler.log(
        %{
          level: :error,
          msg: {:string, "issues app crash"},
          meta: %{
            pid: self(),
            mfa: {Ecto.Adapters.SQL, :query, 4},
            application: :goodbase_issues,
            crash_reason: {%RuntimeError{message: "query failed"}, stack}
          }
        },
        %{}
      )

      # Non-internal OTP crash is captured.
      LoggerHandler.log(
        %{
          level: :error,
          msg: {:string, "worker crashed"},
          meta: %{
            pid: self(),
            registered_name: MyApp.Worker,
            request_id: "job-corr-7",
            crash_reason: {%RuntimeError{message: "worker boom"}, stack}
          }
        },
        %{}
      )

      # Uncaught throw is classified as "throw", not "ErlangError".
      LoggerHandler.log(
        %{
          level: :error,
          msg: {:string, "uncaught throw"},
          meta: %{
            pid: self(),
            registered_name: MyApp.Parser,
            crash_reason: {{:nocatch, :invalid_token}, throw_stack}
          }
        },
        %{}
      )

      :ok = LocalWriter.flush()

      errors = Issues.list_errors()
      assert length(errors) == 2

      runtime_error = Enum.find(errors, &(&1.kind == "RuntimeError"))
      assert runtime_error.source_function == "MyApp.Worker.handle_info/2"
      assert [occ] = Issues.list_occurrences(runtime_error.id)
      assert occ.correlation_id == "job-corr-7"
      assert occ.context["source"] == "logger"

      throw_error = Enum.find(errors, &(&1.kind == "throw"))
      assert throw_error.source_function == "MyApp.Parser.parse/1"
      assert throw_error.reason =~ "throw"
    end
  end
end
