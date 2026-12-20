defmodule GoodBase.RealtimeTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AccountsFixtures
  import Phoenix.ChannelTest
  alias GoodBase.{Accounts, Hooks, Oauth, Realtime, TestEnv}
  alias GoodBase.Accounts.Scope
  alias GoodBase.Realtime.TestSocket
  alias GoodBaseWeb.AppChannel

  @moduletag :oauth
  unless Oauth.enabled?(), do: @moduletag(skip: "OAuth disabled")

  defmodule ResourcePolicy do
    @behaviour Hooks.Provider
    @behaviour Hooks.Callback

    @impl true
    def handlers do
      [
        %Hooks.Handler{
          key: "realtime.resource.authorize",
          version: 1,
          kind: :check,
          id: "fixture.members",
          callback: __MODULE__
        }
      ]
    end

    @impl true
    def call(%{context: context}, data) do
      {pid, result} = Application.fetch_env!(:goodbase_realtime, :test_policy)
      send(pid, {:checked, context.scope.account.id, data})
      if result == :raise, do: raise("down"), else: result
    end
  end

  defp install_policy(result) do
    previous = Hooks.runtime()
    on_exit(fn -> :persistent_term.put(Hooks, previous) end)
    providers = Application.get_env(:goodbase, :extra_hook_providers, [])

    TestEnv.put_env_on_exit(
      :goodbase,
      :extra_hook_providers,
      Keyword.put(providers, :resource_policy, ResourcePolicy)
    )

    TestEnv.put_env_on_exit(:goodbase_realtime, :test_policy, {self(), result})
    Hooks.validate!()
  end

  setup do
    for {app, k, value} <- [
          {:goodbase_web, :api_channels, %{"changes" => Realtime.ChangesChannel}},
          {:goodbase_realtime, :resources,
           [
             members: [
               permission: "members:view",
               audience: :account,
               sources: [[stream: "main", table: "public.members", operations: [:update]]]
             ]
           ]}
        ] do
      old = Application.get_env(app, k)
      Application.put_env(app, k, value)

      on_exit(fn ->
        if old, do: Application.put_env(app, k, old), else: Application.delete_env(app, k)
      end)
    end

    user = user_fixture()
    account = account_fixture()
    account_user_fixture(user, account, :owner)
    {{:ok, s}, proof} = TestSocket.connect_oauth(user)

    %{
      s: s,
      user: user,
      proof: proof,
      topic: "app:changes:#{account.slug}:members",
      params: %{"v" => 1, "account_id" => account.id},
      id: account.id
    }
  end

  test "rejects wrong binding, other principals and client filters", c do
    for {s, t, p} <- [
          {c.s, c.topic, Map.put(c.params, "account_id", Ecto.UUID.generate())},
          {c.s, c.topic, Map.put(c.params, "filter", 1)},
          {c.s, c.topic <> "*", c.params},
          {Phoenix.Socket.assign(c.s, :socket_auth, {:oauth, "u", "c"}), c.topic, c.params},
          {Phoenix.Socket.assign(c.s, :socket_auth, {:api_key, "k"}), c.topic, c.params},
          {Phoenix.Socket.assign(c.s, :bound_account_id, c.id), c.topic, c.params}
        ] do
      assert {:error, %{reason: "not_found"}} = subscribe_and_join(s, AppChannel, t, p)
    end

    assert {:error, %{reason: "insufficient_scope"}} =
             subscribe_and_join(
               Phoenix.Socket.assign(c.s, :scopes, ["api:write"]),
               AppChannel,
               c.topic,
               c.params
             )
  end

  test "the resource hook narrows access on join and before delivering a hint", c do
    install_policy(:ok)
    id = c.id
    assert {:ok, _, _} = subscribe_and_join(c.s, AppChannel, c.topic, c.params)
    assert_receive {:checked, ^id, data}
    assert data == %{"resource" => "members", "permission" => "members:view"}

    Application.put_env(:goodbase_realtime, :test_policy, {self(), {:error, :forbidden}})
    :ok = Realtime.invalidate(id, "members")
    assert_receive {:checked, ^id, ^data}, 500
    assert_push("access_revoked", %{v: 1}, 500)
    refute_push("invalidate", _)

    assert {:error, %{reason: "not_found"}} =
             subscribe_and_join(c.s, AppChannel, c.topic, c.params)
  end

  test "legacy resource denial short circuits the hook and failed checks close for retry", c do
    install_policy(:raise)
    resources = Realtime.resources()

    Application.put_env(
      :goodbase_realtime,
      :resources,
      put_in(resources, [:members, :authorize], fn _ -> false end)
    )

    assert {:error, %{reason: "not_found"}} =
             subscribe_and_join(c.s, AppChannel, c.topic, c.params)

    refute_received {:checked, _, _}

    Application.put_env(:goodbase_realtime, :resources, resources)

    assert {:error, %{reason: "unavailable"}} =
             subscribe_and_join(c.s, AppChannel, c.topic, c.params)

    assert_receive {:checked, _, _}
  end

  test "private scoped delivery coalesces, permissions refresh and queued work rechecks the grant",
       c do
    assert {:ok, %{v: 1}, s} = subscribe_and_join(c.s, AppChannel, c.topic, c.params)
    :ok = Realtime.invalidate(Ecto.UUID.generate(), "members")
    refute_push("invalidate", _, 150)
    for _ <- 1..5, do: :ok = Realtime.invalidate(c.id, "members")
    assert_push("invalidate", frame, 500)
    assert frame == %{v: 1}
    refute_push("invalidate", _, 120)
    send(s.channel_pid, {:permissions_changed, c.id})
    assert_push("invalidate", %{v: 1})
    :ok = Realtime.invalidate(c.id, "members")
    :ok = Oauth.Grants.revoke_api(Scope.for_user(c.user), c.proof.client_id)
    assert_push("access_revoked", %{v: 1}, 500)
    refute_push("invalidate", _)
  end

  test "quiet channel rechecks suspended accounts even without a notification", c do
    assert {:ok, _, s} = subscribe_and_join(c.s, AppChannel, c.topic, c.params)
    Repo.update!(Ecto.Changeset.change(Accounts.get_account(c.id), status: :suspended))
    send(s.channel_pid, :verify)
    assert_push("access_revoked", %{v: 1}, 500)

    assert {:error, %{reason: "not_found"}} =
             subscribe_and_join(c.s, AppChannel, c.topic, c.params)
  end

  test "channel limit is shared across sockets of the same user", c do
    previous = Application.get_env(:goodbase_realtime, :max_topics, 20)
    Application.put_env(:goodbase_realtime, :max_topics, 1)
    on_exit(fn -> Application.put_env(:goodbase_realtime, :max_topics, previous) end)
    assert {:ok, _, _} = subscribe_and_join(c.s, AppChannel, c.topic, c.params)
    {{:ok, phone}, _proof} = TestSocket.connect_oauth(c.user)

    for socket <- [c.s, phone] do
      assert {:error, %{reason: "throttled", retry_after_ms: 60_000}} =
               subscribe_and_join(socket, AppChannel, c.topic, c.params)
    end
  end

  test "invalid policy suppresses a pending hint and closes for recovery", c do
    assert {:ok, _, s} = subscribe_and_join(c.s, AppChannel, c.topic, c.params)
    ref = Process.monitor(s.channel_pid)
    :ok = Realtime.invalidate(c.id, "members")

    Application.put_env(:goodbase_realtime, :resources,
      members: [audience: :account, permission: "unknown:missing"]
    )

    assert_receive {:DOWN, ^ref, :process, _, :normal}, 1000
    refute_push("invalidate", _)
  end

  test "adapter only publishes registered empty projections", c do
    route = %{"resource" => "members", "fields" => []}

    change = %{
      "version" => 1,
      "table" => "public.members",
      "stream" => "main",
      "operation" => "update",
      "account_id" => c.id,
      "fields" => %{}
    }

    :ok = Realtime.CDCDestination.validate!(change, route)

    assert_raise FunctionClauseError, fn ->
      Realtime.CDCDestination.validate!(change, %{route | "fields" => ["id"]})
    end

    assert {:error, :disabled} =
             Realtime.CDCDestination.deliver(%{change | "stream" => "other"}, route)

    :ok = Realtime.CDCDestination.deliver(change, route)
  end
end
