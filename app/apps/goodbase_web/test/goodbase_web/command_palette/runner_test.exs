defmodule GoodBaseWeb.CommandPalette.RunnerTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias GoodBase.Accounts.{Scope, User}
  alias GoodBaseWeb.CommandPalette
  alias GoodBaseWeb.CommandPalette.{Builtin, Command, Context}

  defmodule AlphaProvider do
    @behaviour GoodBaseWeb.CommandPalette.Provider

    @impl true
    def commands(_ctx) do
      [
        %Command{
          id: "orders",
          title: "Orders",
          group: "Go to",
          keywords: ["sales", "invoices"],
          navigate: "/orders"
        },
        %Command{
          id: "create-order",
          title: "Create order",
          group: "Actions",
          keywords: ["new"],
          run: fn _ -> {:ok, "Created"} end
        }
      ]
    end

    @impl true
    def search(query, _ctx) do
      [
        %Command{
          id: "order-1",
          title: "Order #1042",
          subtitle: "Matched #{query}",
          group: "Orders",
          navigate: "/orders/1042"
        }
      ]
    end
  end

  defmodule ManyProvider do
    @behaviour GoodBaseWeb.CommandPalette.Provider

    @impl true
    def commands(_ctx) do
      for i <- 1..12 do
        %Command{
          id: "item-#{i}",
          title: "Item #{i}",
          group: "Bulk",
          navigate: "/items/#{i}"
        }
      end
    end
  end

  defmodule RaisingProvider do
    @behaviour GoodBaseWeb.CommandPalette.Provider

    @impl true
    def commands(_ctx), do: raise("boom in commands")

    @impl true
    def search(_query, _ctx), do: raise("boom in search")
  end

  defmodule ExitingProvider do
    @behaviour GoodBaseWeb.CommandPalette.Provider

    @impl true
    def commands(_ctx), do: exit(:kaboom)
  end

  defmodule JunkProvider do
    @behaviour GoodBaseWeb.CommandPalette.Provider

    @impl true
    def commands(_ctx), do: :not_a_list

    @impl true
    def search(_query, _ctx), do: [%Command{id: "bad", title: "No target"}]
  end

  defmodule SlowProvider do
    @behaviour GoodBaseWeb.CommandPalette.Provider

    @impl true
    def commands(_ctx) do
      Process.sleep(5_000)
      [%Command{id: "late", title: "Late", navigate: "/late"}]
    end

    @impl true
    def search(_query, _ctx) do
      Process.sleep(5_000)
      [%Command{id: "late-search", title: "Late", navigate: "/late"}]
    end
  end

  setup do
    previous = Application.fetch_env(:goodbase_web, :command_palette)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:goodbase_web, :command_palette, value)
        :error -> Application.delete_env(:goodbase_web, :command_palette)
      end
    end)

    ctx = %Context{scope: Scope.for_user(%User{id: Ecto.UUID.generate(), email: "a@example.com"})}
    {:ok, ctx: ctx}
  end

  describe "providers/0" do
    test "includes Builtin first by default and appends configured providers" do
      Application.put_env(:goodbase_web, :command_palette, providers: [AlphaProvider])
      assert CommandPalette.providers() == [Builtin, AlphaProvider]
    end

    test "omits Builtin when builtin: false" do
      Application.put_env(:goodbase_web, :command_palette,
        builtin: false,
        providers: [AlphaProvider]
      )

      assert CommandPalette.providers() == [AlphaProvider]
    end

    test "ignores malformed config entries without crashing" do
      Application.put_env(:goodbase_web, :command_palette,
        builtin: false,
        providers: [AlphaProvider, :not_loaded_mod, "string", 123]
      )

      log =
        capture_log(fn ->
          assert CommandPalette.providers() == [AlphaProvider]
        end)

      assert log =~ "command_palette"
    end
  end

  describe "load_commands/2" do
    test "skips raising, exiting, junk, and slow providers while keeping healthy ones", %{
      ctx: ctx
    } do
      Application.put_env(:goodbase_web, :command_palette,
        builtin: false,
        providers: [
          AlphaProvider,
          RaisingProvider,
          ExitingProvider,
          JunkProvider,
          SlowProvider
        ]
      )

      log =
        capture_log(fn ->
          entries = CommandPalette.load_commands(ctx, timeout: 60)
          assert Enum.map(entries, & &1.command.id) == ["orders", "create-order"]
        end)

      assert log =~ "RaisingProvider"
      assert log =~ "ExitingProvider"
      assert log =~ "JunkProvider"
      assert log =~ "SlowProvider"
    end
  end

  describe "filter_commands/2" do
    test "matches case-insensitively when every word matches title or keywords", %{ctx: ctx} do
      Application.put_env(:goodbase_web, :command_palette,
        builtin: false,
        providers: [AlphaProvider]
      )

      entries = CommandPalette.load_commands(ctx)

      assert length(CommandPalette.filter_commands(entries, "")) == 2
      assert length(CommandPalette.filter_commands(entries, "   ")) == 2

      assert Enum.map(CommandPalette.filter_commands(entries, "ORD"), & &1.command.id) == [
               "orders",
               "create-order"
             ]

      assert Enum.map(CommandPalette.filter_commands(entries, "inv ord"), & &1.command.id) == [
               "orders"
             ]

      assert Enum.map(CommandPalette.filter_commands(entries, "new create"), & &1.command.id) == [
               "create-order"
             ]

      assert CommandPalette.filter_commands(entries, "orders nonexistent") == []
    end
  end

  describe "group_entries/3" do
    test "preserves group order and caps each group at 8 entries", %{ctx: ctx} do
      Application.put_env(:goodbase_web, :command_palette,
        builtin: false,
        providers: [AlphaProvider, ManyProvider]
      )

      entries = CommandPalette.load_commands(ctx)
      groups = CommandPalette.group_entries(entries, [])

      assert Enum.map(groups, &elem(&1, 0)) == ["Go to", "Actions", "Bulk"]
      {_heading, bulk_items} = List.keyfind(groups, "Bulk", 0)
      assert length(bulk_items) == 8
      assert Enum.map(bulk_items, & &1.command.id) == Enum.map(1..8, &"item-#{&1}")
    end
  end

  describe "start_search/5 and cancel_searches/1" do
    test "does not start searches for queries shorter than 2 trimmed characters", %{ctx: ctx} do
      Application.put_env(:goodbase_web, :command_palette,
        builtin: false,
        providers: [AlphaProvider]
      )

      assert CommandPalette.start_search("", ctx, self(), 1) == []
      assert CommandPalette.start_search(" a ", ctx, self(), 1) == []
    end

    test "runs per-provider async searches and isolates faulty and slow providers", %{ctx: ctx} do
      Application.put_env(:goodbase_web, :command_palette,
        builtin: false,
        providers: [AlphaProvider, RaisingProvider, JunkProvider, SlowProvider]
      )

      log =
        capture_log(fn ->
          handles = CommandPalette.start_search("  ord  ", ctx, self(), 7, timeout: 60)
          assert length(handles) == 4

          assert_receive {:command_palette_search_result, 7, 0, [entry]}, 500
          assert entry.command.id == "order-1"
          assert entry.command.subtitle == "Matched ord"

          assert_receive {:command_palette_search_timeout, 7, 3, slow_pid}, 500
          assert is_pid(slow_pid)

          CommandPalette.cancel_searches(handles)
          refute Process.alive?(slow_pid)
        end)

      assert log =~ "RaisingProvider"
      assert log =~ "JunkProvider"
    end
  end

  describe "run_action/3" do
    test "reports all four valid return shapes and wraps raises into a generic error", %{ctx: ctx} do
      cases = [
        {:ok, :ok},
        {{:ok, "Done!"}, {:ok, "Done!"}},
        {{:navigate, "/users/settings"}, {:navigate, "/users/settings"}},
        {{:error, "Denied"}, {:error, "Denied"}}
      ]

      for {returned, expected} <- cases do
        cmd = %Command{id: "a", title: "A", run: fn _ -> returned end}
        {:ok, _pid} = CommandPalette.run_action(cmd, ctx, self())
        assert_receive {:command_palette_action_result, ^expected}, 500
      end

      log =
        capture_log(fn ->
          raising = %Command{id: "r", title: "R", run: fn _ -> raise "secret boom" end}
          {:ok, _pid} = CommandPalette.run_action(raising, ctx, self())
          assert_receive {:command_palette_action_result, {:error, msg}}, 500
          refute msg =~ "secret boom"
        end)

      assert log =~ "secret boom"
    end

    test "rejects external navigate targets returned by run", %{ctx: ctx} do
      log =
        capture_log(fn ->
          cmd = %Command{
            id: "bad",
            title: "Bad",
            run: fn _ -> {:navigate, "https://evil.example"} end
          }

          {:ok, _pid} = CommandPalette.run_action(cmd, ctx, self())
          assert_receive {:command_palette_action_result, {:error, _msg}}, 500
        end)

      assert log =~ "invalid"
    end

    test "continues running unlinked even after the caller exits", %{ctx: ctx} do
      test_pid = self()

      cmd = %Command{
        id: "slow-write",
        title: "Slow write",
        run: fn _ ->
          Process.sleep(40)
          send(test_pid, :write_completed)
          :ok
        end
      }

      caller =
        spawn(fn ->
          {:ok, _pid} = CommandPalette.run_action(cmd, ctx, self())
        end)

      ref = Process.monitor(caller)
      assert_receive {:DOWN, ^ref, :process, ^caller, :normal}, 500
      assert_receive :write_completed, 500
    end
  end
end
