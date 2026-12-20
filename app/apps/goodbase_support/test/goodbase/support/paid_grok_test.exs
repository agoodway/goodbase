defmodule GoodBase.Support.PaidGrokTest do
  use GoodBase.Support.DataCase, async: false
  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures, only: [account_scope_fixture: 2]
  import GoodBase.SupportFixtures

  alias GoodBase.{ServiceAccounts, Spending, SpendingFixtures, TestEnv}
  alias GoodBase.Spending.{Call, Execution}
  alias GoodBase.Support.{Message, ResponderRunner}
  alias GoodBase.Support.Paid.{Authority, GrokAdapter, Turn}
  alias GoodBase.Support.Responders.Grok

  defmodule Lookup do
    @behaviour GoodBase.Spending.Adapter

    @impl true
    def authorize(scope, origin), do: GrokAdapter.authorize(scope, origin)

    @impl true
    def bound(%{}, _), do: {:ok, %{"tokens" => 10}}

    @impl true
    def send_once(args, _, id) do
      send(self(), {:lookup, args, id, Repo.in_transaction?()})
      {:confirmed, {:ok, %{"answer" => 42}}, %{"tokens" => 3}, "lookup-" <> id}
    end
  end

  def extra_tools(_, _, _) do
    [
      %{
        name: "lookup",
        description: "find",
        parameters: %{"type" => "object"},
        billing: Process.get(:billing, :free),
        execute:
          Process.get(:tool_callback, fn _, context ->
            send(self(), {:tool, context})
            {:ok, %{answer: 42}}
          end)
      }
    ]
  end

  setup do
    %{account: account, user: user} = scoped_member_fixture(:owner)
    session = session_fixture(%{account_id: account.id, user_id: user.id, responder_mode: :bot})
    trigger = message_fixture(session, %{sender_user_id: user.id})
    admin = user_scope_fixture(superadmin_fixture())
    line = %{"rate" => 1, "block" => 1, "minimum" => 0, "increment" => 1}
    limits = %{"calls" => 10, "money" => 200_000}

    op =
      SpendingFixtures.operation("support", %{
        adapter: GrokAdapter,
        permission: "support:create",
        policy: %{
          classification: "internal",
          redaction: "strict",
          model: "grok",
          overhead_tokens: 100,
          tools: ~w(create_support_ticket capture_visitor_email escalate_to_human lookup)
        },
        maximum: %{"input_tokens" => 16_000, "output_tokens" => 100},
        lines: %{"input_tokens" => line, "output_tokens" => line},
        lifetime: limits,
        price_ceiling: 16_100
      })

    service = %{op | authority: Authority, permission: "support:paid_reply"}

    lookup =
      SpendingFixtures.operation("support", %{adapter: Lookup, permission: "support:create"})

    SpendingFixtures.install(%{"chat" => op, "bot" => service, "tool.lookup" => lookup},
      enabled: true,
      covered_account_ids: [account.id]
    )

    for target <- [
          "installation",
          "account/" <> account.id,
          "principal/" <> user.id,
          "operation/#{account.id}/chat",
          "operation/#{account.id}/tool.lookup",
          "provider/recording",
          "sku/tiny"
        ] do
      assert {:ok, 1} = Spending.set_policy(admin, target, 0, limits, "setup")
    end

    TestEnv.put_env_on_exit(:goodbase_support, :bot_enabled, true)
    TestEnv.put_env_on_exit(:goodbase_support, :responder_context_provider, __MODULE__)
    TestEnv.put_env_on_exit(:goodbase_support, :on_responder_error, :unavailable)
    configure([])
    %{session: session, trigger: trigger, admin: admin, account: account, user: user}
  end

  defp configure(opts) do
    defaults = [
      module: Grok,
      billing: {:spending, member: "chat", service: "bot"},
      api_key: "recording",
      model: "grok",
      max_tokens: 100,
      stream: false,
      req_options: [plug: &record/1]
    ]

    TestEnv.put_env_on_exit(:goodbase_support, :responder, Keyword.merge(defaults, opts))
  end

  defp record(conn) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)

    send(
      self(),
      {:sent, Jason.decode!(body), Plug.Conn.get_req_header(conn, "x-client-request-id"),
       Repo.in_transaction?()}
    )

    [response | rest] = Process.get(:responses, [:answer])
    Process.put(:responses, rest)
    usage = %{"prompt_tokens" => 10, "completion_tokens" => 2}

    case response do
      :timeout ->
        Req.Test.transport_error(conn, :timeout)

      :lost ->
        raise "secret"

      :billed_error ->
        Req.Test.json(conn, %{
          "id" => "billed_failure",
          "usage" => usage,
          "error" => %{"message" => "secret"}
        })

      :error ->
        Plug.Conn.send_resp(conn, 503, "secret")

      {:stream, ending} ->
        stream(conn, ending, usage)

      other ->
        {finish, msg} = completion(other)

        Req.Test.json(conn, %{
          "id" => if(other != :missing, do: Atom.to_string(other)),
          "choices" => [%{"message" => msg, "finish_reason" => Process.get(:finish, finish)}],
          "error" => Process.get(:provider_error),
          "usage" => usage
        })
    end
  end

  defp completion(:tool) do
    tool = %{"id" => "tc", "function" => %{"name" => "lookup", "arguments" => "{}"}}
    {"tool_calls", %{"tool_calls" => [tool]}}
  end

  defp completion(_), do: {"stop", %{"content" => "ok"}}

  defp run(ctx), do: ResponderRunner.run_sync(ctx.session.id, ctx.trigger.id)

  test "one receipt per round, durable free tool and duplicate trigger", ctx do
    Process.put(:responses, [:tool, :answer])
    assert {:ok, :reply} = run(ctx)
    assert_received {:sent, %{"max_tokens" => 100}, [id], false}
    assert Repo.get!(Call, id).evidence == "tool"
    assert_received {:tool, %{round: 0, ordinal: 0, scope: %{user: %{id: _}}}}
    assert_received {:sent, _, [_], false}
    assert [%{state: "completed"}] = Repo.all(Turn)
    assert Repo.aggregate(Call, :count) == 2
    run(ctx)
    refute_received {:sent, _, _, _}
    refute_received {:tool, _}
    assert Repo.aggregate(from(m in Message, where: m.sender_type == :bot), :count) == 1
  end

  for {reason, error} <- [{"length", nil}, {"stop", nil}, {nil, nil}, {"tool_calls", "failed"}] do
    test "billed JSON tools with finish #{inspect(reason)} and error #{inspect(error)} never run",
         ctx do
      Process.put(:responses, [:tool, :answer])
      Process.put(:finish, unquote(reason))
      Process.put(:provider_error, unquote(error))
      assert {:error, _} = run(ctx)
      refute_received {:tool, _}
      assert [%{state: "confirmed", evidence: "tool", units: %{"money" => 12}}] = Repo.all(Call)
      refute Repo.exists?(from m in Message, where: m.sender_type == :bot)
    end
  end

  test "truncated JSON answer is billed but never posted", ctx do
    Process.put(:finish, "length")
    assert {:error, _} = run(ctx)
    assert [%{state: "confirmed", evidence: "answer"}] = Repo.all(Call)
    refute Repo.exists?(from m in Message, where: m.sender_type == :bot)
  end

  test "billed errors settle without posting a reply", ctx do
    Process.put(:responses, [:billed_error])
    assert {:error, _} = run(ctx)

    assert [%{state: "confirmed", evidence: "billed_failure", units: %{"money" => 12}}] =
             Repo.all(Call)

    refute Repo.exists?(from m in Message, where: m.sender_type == :bot)
  end

  for mode <- [:free, nil] do
    test "a #{inspect(mode)} responder passes context to free tools", ctx do
      TestEnv.merge_keyword_env(:goodbase, Spending, covered_account_ids: [])
      configure(billing: unquote(mode))
      Process.put(:responses, [:tool, :answer])
      assert {:ok, :reply} = run(ctx)
      assert_received {:tool, %{round: 0, ordinal: 0, scope: nil} = context}
      assert context.turn_id == ctx.trigger.id
      assert context.session_id == ctx.session.id
      assert context.account_id == ctx.account.id
      assert Repo.all(Call) == []
    end

    test "a #{inspect(mode)} responder cannot invoke a paid tool without a turn", ctx do
      TestEnv.merge_keyword_env(:goodbase, Spending, covered_account_ids: [])
      configure(billing: unquote(mode))
      Process.put(:billing, {:spending, "tool.lookup"})

      Process.put(:tool_callback, fn _ ->
        send(self(), :unmetered_tool)
        {:ok, %{answer: 42}}
      end)

      Process.put(:responses, [:tool, :answer])

      result = run(ctx)
      assert_received {:sent, _, _, false}
      refute_received :unmetered_tool
      assert {:error, :unavailable} = result
      refute_received {:sent, _, _, _}
      assert Repo.all(Call) == []
    end
  end

  test "an abandoned checkpoint goes to review without resending", ctx do
    TestEnv.put_env_on_exit(:goodbase_support, :on_responder_error, :handoff)
    opts = Application.fetch_env!(:goodbase_support, :responder)
    {:ok, paid} = Turn.prepare(ctx.trigger, %{session: ctx.session, opts: opts})

    Repo.update_all(from(t in Turn, where: t.id == ^paid.turn.id),
      set: [progress: %{"round:0" => "pending"}, updated_at: ~U[2020-01-01 00:00:00.000000Z]]
    )

    assert {:ok, :handoff} = run(ctx)
    refute_received {:sent, _, _, _}
    assert Repo.all(Call) == []
  end

  test "a member pays separately for the lookup and both model rounds", ctx do
    Process.put(:billing, {:spending, "tool.lookup"})
    Process.put(:responses, [:tool, :answer])
    assert {:ok, :reply} = run(ctx)
    assert_received {:lookup, %{}, id, false}
    refute_received {:tool, _}

    assert %Call{state: "confirmed", units: %{"money" => 3}, execution_id: execution} =
             Repo.get!(Call, id)

    assert %Execution{operation: "tool.lookup", user_id: user} = Repo.get!(Execution, execution)
    assert user == ctx.user.id

    assert Enum.sort(Repo.all(from c in Call, select: c.evidence)) == [
             "answer",
             "lookup-" <> id,
             "tool"
           ]
  end

  test "a paid tool cannot reuse the model operation", ctx do
    Process.put(:billing, {:spending, "chat"})
    reject_lookup(ctx)
  end

  defp reject_lookup(ctx) do
    Process.put(:responses, [:tool, :answer])
    assert {:error, :unavailable} = run(ctx)
    assert [%Call{state: "confirmed", evidence: "tool"}] = Repo.all(Call)
    refute_received {:lookup, _, _, _}
    refute_received {:tool, _}
  end

  test "paid tool denial stops after first round", ctx do
    Process.put(:billing, {:spending, "unregistered"})
    Process.put(:responses, [:tool, :answer])
    assert {:error, _} = run(ctx)
    assert_received {:sent, _, _, false}
    refute_received {:sent, _, _, _}
    refute_received {:tool, _}
  end

  for scenario <- [
        :timeout,
        :lost,
        :error,
        :missing,
        {:stream, :missing},
        {:stream, :lost},
        {:stream, :wrong}
      ] do
    @scenario scenario
    test "holds exposure without replay after #{inspect(scenario)}", ctx do
      configure(stream: is_tuple(@scenario))
      Process.put(:responses, [@scenario])
      assert {:error, _} = run(ctx)
      assert_received {:sent, _, _, false}
      assert [%{state: "uncertain", units: %{"money" => money}}] = Repo.all(Call)
      assert money > 0
      run(ctx)
      refute_received {:sent, _, _, _}
      refute Repo.exists?(from m in Message, where: m.sender_type == :bot)
    end
  end

  for ending <- [:length, :error_frame, :unfinished] do
    test "settles billed #{ending} stream without running tools", ctx do
      configure(stream: true)
      Process.put(:responses, [{:stream, unquote(ending)}])
      assert {:error, _} = run(ctx)
      refute_received {:tool, _}
      assert [%{state: "confirmed", evidence: "stream", units: %{"money" => 12}}] = Repo.all(Call)
      refute Repo.exists?(from m in Message, where: m.sender_type == :bot)
    end
  end

  test "complete streamed tool calls can advance to a second round", ctx do
    configure(stream: true)
    Process.put(:responses, [{:stream, :tool_calls}, {:stream, :done}])
    assert {:ok, :reply} = run(ctx)
    assert_received {:tool, %{round: 0, ordinal: 0}}
    assert Repo.aggregate(Call, :count) == 2
  end

  test "stream requires terminal usage", ctx do
    configure(stream: true)
    Process.put(:responses, [{:stream, :done}])
    assert {:ok, :reply} = run(ctx)
    assert_received {:sent, %{"stream_options" => %{"include_usage" => true}}, _, false}
    assert [%{state: "confirmed", evidence: "stream", units: %{"money" => 12}}] = Repo.all(Call)
  end

  test "covered accounts require custom responders to declare their billing mode", ctx do
    configure(module: GoodBase.Support.TestResponder, billing: nil)
    assert {:error, :unavailable} = run(ctx)
    configure(module: GoodBase.Support.TestResponder, billing: :free)
    assert {:ok, :reply} = run(ctx)
    assert Repo.all(Call) == []
  end

  test "covered legacy and conflicting request options cannot send", ctx do
    for opts <- [
          [billing: nil],
          [billing: {:spending, "chat"}],
          [req_options: [plug: &record/1, retry: true]],
          [max_tokens: nil]
        ] do
      configure(opts)
      assert {:error, _} = run(ctx)
      refute_received {:sent, _, _, _}
    end

    configure(billing: :free)
    assert {:ok, :reply} = run(ctx)
    assert Repo.all(Call) == []
  end

  test "prior human reply prevents dispatch", ctx do
    message_fixture(ctx.session, %{sender_type: :admin})
    run(ctx)
    refute_received {:sent, _, _, _}
  end

  test "anonymous sessions need an explicit sponsor", ctx do
    session = session_fixture(%{account_id: ctx.account.id, responder_mode: :bot})
    assert {:error, _} = run(%{session: session, trigger: message_fixture(session)})
    refute_received {:sent, _, _, _}
  end

  defp stream(conn, ending, usage) do
    line =
      ~s(data: {"id":"stream","choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}\n\n)

    terminal = ~s(data: {"id":"stream","choices":[],"usage":#{Jason.encode!(usage)}}\n\n)

    data =
      case ending do
        :done ->
          line <> terminal <> "data: [DONE]\n\n"

        :missing ->
          line <> "data: [DONE]\n\n"

        :wrong ->
          line <> String.replace(terminal, "stream", "other") <> "data: [DONE]\n\n"

        :lost ->
          line <> terminal

        reason ->
          tool_stream(reason, terminal)
      end

    Plug.Conn.send_resp(conn, 200, data)
  end

  defp tool_stream(reason, terminal) do
    tool =
      ~s(data: {"id":"stream","choices":[{"delta":{"tool_calls":[{"index":0,"id":"tc","function":{"name":"lookup","arguments":"{}"}}]}}]}\n\n)

    finish =
      case reason do
        :unfinished ->
          ""

        :error_frame ->
          ~s(data: {"id":"stream","error":{"message":"failed"}}\n\ndata: {"id":"stream","choices":[{"delta":{},"finish_reason":"tool_calls"}]}\n\n)

        _ ->
          ~s(data: {"id":"stream","choices":[{"delta":{},"finish_reason":"#{reason}"}]}\n\n)
      end

    data = tool <> finish <> terminal <> "data: [DONE]\n\n"
    if reason == :tool_calls, do: String.replace(data, "stream", "first"), else: data
  end

  defp sponsor(ctx) do
    TestEnv.put_env_on_exit(:goodbase, ServiceAccounts,
      safe_permissions: ["support:paid_reply"],
      resolvers: [support_paid: Authority]
    )

    scope = account_scope_fixture(ctx.user, ctx.account)
    {:ok, bot} = ServiceAccounts.create(scope, %{name: "Sponsor", purpose: "support"})

    {:ok, bot} =
      ServiceAccounts.update(scope, bot.id, %{daily_usd_cents: 50},
        lock_version: bot.lock_version,
        reason: "setup"
      )

    {:ok, bot} =
      ServiceAccounts.replace_permissions(scope, bot.id, ["support:paid_reply"],
        lock_version: bot.lock_version,
        reason: "setup"
      )

    for target <- ["principal/" <> bot.id, "operation/#{ctx.account.id}/bot"] do
      assert {:ok, 1} =
               Spending.set_policy(
                 ctx.admin,
                 target,
                 0,
                 %{"calls" => 10, "money" => 200_000},
                 "setup"
               )
    end

    configure(
      sponsors: %{
        ctx.account.id => %{
          account_id: ctx.account.id,
          service_account_id: bot.id,
          generation: bot.generation
        }
      }
    )

    {scope, bot}
  end

  test "an anonymous sponsor covers model calls only", ctx do
    sponsor(ctx)
    session = session_fixture(%{account_id: ctx.account.id, responder_mode: :bot})
    Process.put(:billing, {:spending, "tool.lookup"})
    reject_lookup(%{session: session, trigger: message_fixture(session)})
  end

  test "anonymous grant is session-specific and cannot survive revocation", ctx do
    {scope, bot} = sponsor(ctx)
    session = session_fixture(%{account_id: ctx.account.id, responder_mode: :bot})
    Process.put(:responses, [:tool, :answer])
    assert {:ok, :reply} = run(%{session: session, trigger: message_fixture(session)})
    assert_received {:sent, _, _, false}
    assert_received {:tool, %{scope: nil}}
    assert_received {:sent, _, _, false}

    {:ok, _} =
      ServiceAccounts.revoke(scope, bot.id, lock_version: bot.lock_version, reason: "rotation")

    assert {:error, _} = run(%{session: session, trigger: message_fixture(session)})
    refute_received {:sent, _, _, _}
  end
end
