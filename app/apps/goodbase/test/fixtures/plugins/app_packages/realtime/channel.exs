ExUnit.start(autorun: false)

defmodule RealtimeChannelTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AccountsFixtures
  import Phoenix.ChannelTest
  alias GoodBase.Accounts.Scope
  alias GoodBase.CDC.Dispatcher
  alias GoodBase.{Credentials, Oauth, Realtime}
  alias GoodBase.Realtime.CDCDestination
  alias GoodBaseWeb.{ApiSocket, AppChannel}

  @endpoint GoodBaseWeb.Endpoint
  @compile {:no_warn_undefined, Dispatcher}

  test "the installation routes private changes and stops delivery on revocation" do
    user = user_fixture()
    account = account_fixture()
    account_user_fixture(user, account, :owner)

    {:ok, %{oauth_info: %{proof: proof}}} =
      user
      |> oauth_access_token_fixture(scopes: ["api:read"])
      |> Credentials.authenticate_bearer(channel: :api, resource: Oauth.api_url())

    token = ApiSocket.sign_token(%{v: 2, auth: :oauth, proof: proof})

    {:ok, socket} = connect(ApiSocket, %{"token" => token})
    topic = "app:changes:#{account.slug}:members"
    params = %{"v" => 1, "account_id" => account.id}
    assert {:ok, %{v: 1}, joined} = subscribe_and_join(socket, AppChannel, topic, params)

    assert {:error, %{reason: "throttled"}} =
             subscribe_and_join(socket, AppChannel, topic, params)

    ref = Process.monitor(joined.channel_pid)

    if :goodbase_cdc in Application.fetch_env!(:goodbase, :active_apps) do
      dispatch(account.id)
    else
      :ok = Realtime.invalidate(account.id, "members")
    end

    assert_push("invalidate", frame, 1000)
    assert frame == %{v: 1}
    :ok = Oauth.Grants.revoke_api(Scope.for_user(user), proof.client_id)
    :ok = Realtime.invalidate(account.id, "members")
    assert_receive {:DOWN, ^ref, :process, _, :normal}, 1000
    refute_push("invalidate", _)

    assert {:error, %{reason: "not_found"}} =
             subscribe_and_join(socket, AppChannel, topic, params)
  end

  defp dispatch(id) do
    route = [resource: "members", fields: []]

    meta = %{
      "version" => 1,
      "table" => "public.members",
      "operation" => "update",
      "stream" => "main"
    }

    :ok = CDCDestination.validate!(meta, Map.new(route, fn {k, v} -> {to_string(k), v} end))
    Repo.query!("INSERT INTO cdc_streams VALUES ('main','{}','0/1',now())")
    Repo.query!("INSERT INTO cdc_receipts(stream,lsn,shape) VALUES ('main','1/0','x')")
    Repo.query!("INSERT INTO cdc_changes VALUES ('main','1/0',0,$1)", [meta])

    Repo.query!(
      """
      INSERT INTO cdc_work(stream,lsn,ordinal,destination,account_id,adapter,revision,route,fields)
      VALUES ('main','1/0',0,'refresh',$1::text::uuid,$2,'x',$3,'{}')
      """,
      [id, to_string(CDCDestination), Map.new(route)]
    )

    opts = [
      stream: "main",
      destinations: [refresh: CDCDestination],
      tables: %{"public.members" => [operations: [update: [routes: [refresh: route]]]]}
    ]

    :complete = Dispatcher.once(opts)
    :idle = Dispatcher.once(opts)
  end
end

%{total: 1, failures: 0} = ExUnit.run()
:ok = Ecto.Adapters.SQL.Sandbox.mode(GoodBase.Repo, :auto)
