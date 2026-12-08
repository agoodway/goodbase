defmodule GoodBaseWeb.DebugLog.ExceptionHandlerTest do
  use ExUnit.Case, async: true

  alias GoodBase.Accounts.{Account, Scope, User}
  alias GoodBase.DebugLog.{Registry, Submission}
  alias GoodBaseWeb.DebugLog.ExceptionHandler
  alias Phoenix.LiveView.Socket

  @request [:phoenix, :router_dispatch, :exception]
  @user_id "6f2c1c1e-0d0b-4a53-9a0f-1c7f1b1f0a01"
  @account_id "6f2c1c1e-0d0b-4a53-9a0f-1c7f1b1f0a02"

  defp stacktrace do
    raise "for the stacktrace"
  rescue
    _error -> __STACKTRACE__
  end

  defp assigns do
    %{
      current_scope: %Scope{user: %User{id: @user_id, email: "a@example.com"}},
      current_account: %Account{id: @account_id, name: "Acme"},
      secret_assign: "do not store"
    }
  end

  defp conn do
    conn = Phoenix.ConnTest.build_conn(:post, "/things/42?token=abc", %{"password" => "hunter2"})
    %{conn | assigns: assigns()}
  end

  defp request_metadata(kind, reason, extra \\ %{}) do
    Map.merge(
      %{
        conn: conn(),
        route: "/things/:id",
        plug: SomeController,
        path_params: %{"id" => "42"},
        kind: kind,
        reason: reason,
        stacktrace: stacktrace()
      },
      extra
    )
  end

  defp live_metadata(kind, reason, extra) do
    Map.merge(
      %{
        socket: %Socket{
          view: GoodBaseWeb.DashboardLive,
          assigns: Map.put(assigns(), :__changed__, %{})
        },
        params: %{"password" => "hunter2"},
        kind: kind,
        reason: reason,
        stacktrace: stacktrace()
      },
      extra
    )
  end

  test "subscribes to the router and LiveView exception events" do
    assert ExceptionHandler.events() == [
             [:phoenix, :router_dispatch, :exception],
             [:phoenix, :live_view, :mount, :exception],
             [:phoenix, :live_view, :handle_params, :exception],
             [:phoenix, :live_view, :handle_event, :exception],
             [:phoenix, :live_component, :handle_event, :exception]
           ]
  end

  test "is registered at boot" do
    assert ExceptionHandler in Registry.handlers()
  end

  describe "a request" do
    test "an exception is stored at the error level with the route pattern" do
      metadata = request_metadata(:error, %RuntimeError{message: "boom"})

      assert {:ok, %{level: :error, account_id: @account_id, data: data}} =
               ExceptionHandler.project(@request, %{duration: 1}, metadata)

      assert data["kind"] == "error"
      assert data["exception"] == "RuntimeError"
      assert data["message"] == "** (RuntimeError) boom"
      assert data["stacktrace"] =~ "exception_handler_test.exs"
      assert data["source"] == "request"
      assert data["method"] == "POST"
      assert data["route"] == "/things/:id"
      assert data["user_id"] == @user_id
    end

    test "stores no params, query string, headers or other assigns" do
      metadata = request_metadata(:error, %RuntimeError{message: "boom"})
      {:ok, %{data: data}} = ExceptionHandler.project(@request, %{}, metadata)

      assert Enum.sort(Map.keys(data)) ==
               ~w(exception kind message method route source stacktrace user_id)

      refute inspect(data) =~ "hunter2"
      refute inspect(data) =~ "abc"
      refute inspect(data) =~ "do not store"
    end

    test "an error wrapped by a controller is unwrapped, with the conn it carries" do
      inner_stack = stacktrace()
      bare_conn = Phoenix.ConnTest.build_conn(:get, "/things/42")

      wrapper = %Plug.Conn.WrapperError{
        conn: conn(),
        kind: :error,
        reason: %ArgumentError{message: "bad"},
        stack: inner_stack
      }

      metadata = request_metadata(:error, wrapper, %{conn: bare_conn})

      assert {:ok, %{account_id: @account_id, data: data}} =
               ExceptionHandler.project(@request, %{}, metadata)

      assert data["exception"] == "ArgumentError"
      assert data["message"] == "** (ArgumentError) bad"
      assert data["user_id"] == @user_id
      assert data["method"] == "POST"
    end

    test "function arguments in the stacktrace are not stored" do
      stacktrace = [
        {MyApp.Billing, :charge, [%{"card" => "4111", "password" => "hunter2"}, :now],
         [file: ~c"lib/my_app/billing.ex", line: 12]},
        {MyApp.Web, :call, 2, [file: ~c"lib/my_app/web.ex", line: 3]}
      ]

      metadata =
        request_metadata(
          :error,
          %FunctionClauseError{module: MyApp.Billing, function: :charge, arity: 2},
          %{
            stacktrace: stacktrace
          }
        )

      assert {:ok, %{data: data}} = ExceptionHandler.project(@request, %{}, metadata)

      assert data["stacktrace"] =~ "MyApp.Billing.charge/2"
      assert data["stacktrace"] =~ "lib/my_app/billing.ex:12"
      refute inspect(data) =~ "hunter2"
      refute inspect(data) =~ "4111"
    end

    test "exceptions that answer below 500 are ignored" do
      for reason <- [
            %Ecto.NoResultsError{message: "none"},
            %GoodBaseWeb.NotFoundError{},
            %Phoenix.Router.NoRouteError{},
            %Plug.Conn.WrapperError{
              conn: conn(),
              kind: :error,
              reason: %GoodBaseWeb.NotFoundError{},
              stack: []
            }
          ] do
        assert ExceptionHandler.project(@request, %{}, request_metadata(:error, reason)) ==
                 :ignore
      end
    end

    test "a throw has no exception module" do
      metadata = request_metadata(:throw, :oops)

      assert {:ok, %{level: :error, data: data}} =
               ExceptionHandler.project(@request, %{}, metadata)

      assert data["kind"] == "throw"
      assert data["exception"] == nil
      assert data["message"] == "** (throw) :oops"
    end

    test "an exit has no exception module" do
      metadata = request_metadata(:exit, :timeout)

      assert {:ok, %{data: %{"kind" => "exit", "exception" => nil}}} =
               ExceptionHandler.project(@request, %{}, metadata)
    end

    test "an Erlang error is named by its normalised exception" do
      metadata = request_metadata(:error, :badarg)

      assert {:ok, %{data: %{"exception" => "ArgumentError"}}} =
               ExceptionHandler.project(@request, %{}, metadata)
    end

    test "a signed-out request stores no user or account" do
      metadata =
        request_metadata(:error, %RuntimeError{message: "boom"}, %{
          conn: Phoenix.ConnTest.build_conn(:get, "/")
        })

      assert {:ok, %{account_id: nil, data: data}} =
               ExceptionHandler.project(@request, %{}, metadata)

      refute Map.has_key?(data, "user_id")
    end
  end

  describe "a LiveView" do
    test "a handle_event exception stores the view and the event name" do
      metadata = live_metadata(:error, %RuntimeError{message: "boom"}, %{event: "save"})

      assert {:ok, %{level: :error, account_id: @account_id, data: data}} =
               ExceptionHandler.project(
                 [:phoenix, :live_view, :handle_event, :exception],
                 %{},
                 metadata
               )

      assert data["source"] == "live_view"
      assert data["view"] == "GoodBaseWeb.DashboardLive"
      assert data["live_event"] == "save"
      assert data["user_id"] == @user_id

      assert Enum.sort(Map.keys(data)) ==
               ~w(exception kind live_event message source stacktrace user_id view)

      refute inspect(data) =~ "hunter2"
    end

    test "a mount exception has no event name" do
      metadata = live_metadata(:error, %RuntimeError{message: "boom"}, %{session: %{}, uri: nil})

      assert {:ok, %{data: data}} =
               ExceptionHandler.project([:phoenix, :live_view, :mount, :exception], %{}, metadata)

      assert data["view"] == "GoodBaseWeb.DashboardLive"
      assert data["live_event"] == nil
    end

    test "a component exception stores the component" do
      metadata =
        live_metadata(:error, %RuntimeError{message: "boom"}, %{
          event: "pick",
          component: Some.Component
        })

      assert {:ok, %{data: data}} =
               ExceptionHandler.project(
                 [:phoenix, :live_component, :handle_event, :exception],
                 %{},
                 metadata
               )

      assert data["component"] == "Some.Component"
      assert data["live_event"] == "pick"
    end

    test "a 404 raised while mounting is ignored" do
      metadata = live_metadata(:error, %GoodBaseWeb.NotFoundError{}, %{})

      assert ExceptionHandler.project([:phoenix, :live_view, :mount, :exception], %{}, metadata) ==
               :ignore
    end
  end

  test "metadata without the exception keys is ignored" do
    assert ExceptionHandler.project(@request, %{}, %{conn: conn()}) == :ignore
  end

  test "a projection becomes a valid entry" do
    metadata = request_metadata(:error, %RuntimeError{message: "boom"})

    assert {:ok, attrs} = Submission.build(ExceptionHandler, @request, %{}, metadata)
    assert attrs.event == "phoenix.router_dispatch.exception"
    assert attrs.level == "error"
    assert attrs.account_id == @account_id
    assert attrs.data["user_id"] == @user_id
  end
end
