defmodule GoodBase.Realtime.HookAdoptionTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AccountsFixtures
  import GoodBase.TestEnv
  import Phoenix.ChannelTest
  alias GoodBase.Hooks.{DeliveryAdapter, Dispatcher, Live, Runtime}
  alias GoodBase.{HooksFixtures, Oauth, Realtime}
  alias GoodBase.Realtime.TestSocket
  alias GoodBaseWeb.AppChannel

  @moduletag :oauth
  unless Oauth.enabled?(), do: @moduletag(skip: "OAuth disabled")

  defmodule Neighbor do
    def join(_, _, socket), do: {:ok, socket}
  end

  test "live hook delivery cannot replay a channel invalidation" do
    channels = Application.get_env(:goodbase_web, :api_channels, %{}) |> Map.new()

    channels =
      Map.merge(channels, %{"changes" => Realtime.ChangesChannel, "neighbor" => Neighbor})

    put_env_on_exit(:goodbase_web, :api_channels, channels)

    put_env_on_exit(:goodbase_realtime, :resources,
      members: [permission: "members:view", audience: :account]
    )

    user = user_fixture()
    account = account_fixture()
    account_user_fixture(user, account, :owner)
    {{:ok, socket}, _proof} = TestSocket.connect_oauth(user)
    topic = "app:changes:#{account.slug}:members"
    params = %{"v" => 1, "account_id" => account.id}
    assert {:ok, _, _} = subscribe_and_join(socket, AppChannel, topic, params)

    unless Process.whereis(Live), do: start_supervised!(Live)
    ctx = HooksFixtures.account(account.id)

    rt =
      Runtime.build!(
        sources: [HooksFixtures.CommerceSource],
        delivery: {DeliveryAdapter, [authorize: fn _, _, _ -> true end]}
      )

    event = "commerce.order.completed"
    {:ok, ref} = Live.subscribe(rt, ctx.scope, event, nil)
    assert :ok = Realtime.invalidate(account.id, "members")
    assert_push("invalidate", %{v: 1}, 500)

    assert {:ok, :done} =
             Repo.transact(fn ->
               :ok = Dispatcher.emit(rt, ctx, event, %{"order_id" => "one", "total_cents" => 900})
               {:ok, :done}
             end)

    assert_receive {:goodbase_signal, ^ref, _, _}, 1000
    Live.unsubscribe(ref)
    refute_push("invalidate", _, 150)

    Application.put_env(:goodbase_web, :api_channels, %{channels | "changes" => false})

    assert {:error, %{reason: "not_found"}} =
             subscribe_and_join(socket, AppChannel, topic, params)

    assert {:ok, _, _} = subscribe_and_join(socket, AppChannel, "app:neighbor", %{})
  end
end
