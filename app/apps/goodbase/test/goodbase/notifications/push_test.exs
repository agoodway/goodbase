defmodule GoodBase.Notifications.PushTest do
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  import GoodBase.NotificationsFixtures

  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization.RolePermission
  alias GoodBase.Notifications

  alias GoodBase.Notifications.{
    APNs,
    Catalog,
    DeliverJob,
    Kind,
    Notification,
    PushDelivery,
    PushDevice,
    PushDevices,
    PushJob
  }

  alias Req.Request

  @token String.duplicate("ab", 32)
  @second String.duplicate("c0", 32)

  setup do
    public_key = configure_apns()
    %{user: user, account: account} = member_with_template_role("member")
    id = Ecto.UUID.generate()
    :ok = PushDevices.register(Scope.for_user(user), id, @token)

    %{
      public_key: public_key,
      user: user,
      account: account,
      scope: account_scope_fixture(user, account),
      id: id
    }
  end

  defp notify(scope, kind \\ "members:added") do
    assert {:ok, 1} = Notifications.notify(scope.account.id, kind, [scope.user.id])
    Repo.get_by!(Notification, account_id: scope.account.id, user_id: scope.user.id, kind: kind)
  end

  defp push_inputs(n) do
    Repo.all(
      from r in "runs",
        prefix: "pgflow",
        where:
          r.flow_slug == "notification_push" and
            fragment("?->>'notification_id'", r.input) == ^n.id,
        select: r.input
    )
  end

  defp queue(n) do
    DeliverJob.run(%{"ids" => [n.id]})
    refute_received {:apns, _, _}
    push_inputs(n)
  end

  defp expire_devices do
    Repo.update_all(PushDevice, set: [updated_at: DateTime.add(DateTime.utc_now(), -7, :day)])
  end

  def key, do: "batch"
  def name, do: "Batch"

  def kinds do
    [
      %Kind{
        name: "batch:alert",
        label: "Alert",
        description: "Batch alert",
        defaults: %{in_app: :immediate, email: :immediate, push: :immediate}
      }
    ]
  end

  def render(n, _scope) do
    send(self(), {:rendered, n.id})
    %{title: "Alert", body: nil, path: nil}
  end

  def render_email(_, _) do
    if Process.delete(:fail_email_render), do: raise("email render failure")
    %{subject: "Alert", text: "Alert"}
  end

  test "all recipients get inbox announcements and push jobs before the first email raises",
       ctx do
    GoodBase.TestEnv.put_env_on_exit(:goodbase, :extra_notification_sources, batch: __MODULE__)
    other = user_fixture()
    account_user_fixture(other, ctx.account)
    other_scope = account_scope_fixture(other, ctx.account)
    other_id = Ecto.UUID.generate()
    :ok = PushDevices.register(other_scope, other_id, @second)
    :ok = Notifications.subscribe(ctx.scope)
    :ok = Notifications.subscribe(other_scope)
    assert {:ok, 2} = Notifications.notify(ctx.account.id, "batch:alert", [ctx.user.id, other.id])
    rows = Repo.all(from n in Notification, where: n.kind == "batch:alert")
    input = %{"ids" => Enum.map(rows, & &1.id)}

    Process.put(:fail_email_render, true)
    assert_raise RuntimeError, "email render failure", fn -> DeliverJob.run(input) end

    for n <- rows do
      id = n.id
      assert_received {:notification, ^id}
      assert Repo.reload(n).channels["push"] == "sent"
      installation = if n.user_id == ctx.user.id, do: ctx.id, else: other_id
      assert [%{"installation_id" => ^installation}] = push_inputs(n)
    end

    assert %{"already_done" => 1, "sent" => 1} = DeliverJob.run(input)

    for n <- rows do
      [job] = push_inputs(n)
      PushJob.run(job)
      assert_received {:apns, _, _}
    end
  end

  test "a push-only batch with no devices makes one target query and skips scopes and rendering",
       ctx do
    GoodBase.TestEnv.put_env_on_exit(:goodbase, :extra_notification_sources, batch: __MODULE__)
    :ok = PushDevices.unregister(ctx.scope, ctx.id)

    ids =
      for _ <- 1..5 do
        user = user_fixture()
        account_user_fixture(user, ctx.account)

        notification_fixture(user, ctx.account, %{
          kind: "batch:alert",
          in_app: :off,
          channels: %{"push" => "immediate"}
        }).id
      end

    handler = make_ref()

    :ok =
      :telemetry.attach(handler, [:goodbase, :repo, :query], &__MODULE__.track_query/4, self())

    on_exit(fn -> :telemetry.detach(handler) end)
    assert %{"none" => 5} = DeliverJob.run(%{"ids" => ids})
    assert_received :target_query
    refute_received :target_query
    refute_received :scope_query
    refute_received {:rendered, _}
    assert Enum.all?(ids, &(push_inputs(%{id: &1}) == []))
  end

  def track_query(_, _, %{query: sql}, pid) when pid == self() do
    if sql =~ "push_devices", do: send(pid, :target_query)
    if sql =~ "account_users", do: send(pid, :scope_query)
  end

  def track_query(_, _, _, _), do: :ok

  test "email recovery does not announce or hand off push", ctx do
    :ok = Notifications.subscribe(ctx.scope)
    n = notify(ctx.scope)
    DeliverJob.run(%{"ids" => [n.id], "broadcast" => false})
    refute_received {:notification, _}
    assert push_inputs(n) == []
    assert Repo.reload(n).channels["push"] == "immediate"
  end

  test "an expired installation and an expired token can be reclaimed independently", ctx do
    other = Scope.for_user(user_fixture())
    new_id = Ecto.UUID.generate()
    assert {:error, :conflict} = PushDevices.register(other, ctx.id, @second)
    assert {:error, :conflict} = PushDevices.register(other, new_id, @token)
    expire_devices()
    assert :ok = PushDevices.register(other, new_id, @token)
    refute Repo.get(PushDevice, ctx.id)
    assert :ok = PushDevices.register(ctx.scope, ctx.id, @second)
    expire_devices()
    assert :ok = PushDevices.register(other, ctx.id, @token)
    assert Repo.get!(PushDevice, ctx.id).user_id == other.user.id
    refute Repo.get(PushDevice, new_id)
    assert {:error, :conflict} = PushDevices.register(ctx.scope, ctx.id, @second)
  end

  test "expiry stops both fan-out and an already queued send", ctx do
    [input] = queue(notify(ctx.scope))
    expire_devices()
    assert [] = queue(notify(ctx.scope, "members:roles_changed"))
    PushJob.run(input)
    refute_received {:apns, _, _}
  end

  test "claiming the same installation and token after expiry cannot inherit the old user's alert",
       ctx do
    [input] = queue(notify(ctx.scope))
    expire_devices()
    other = Scope.for_user(user_fixture())
    assert :ok = PushDevices.register(other, ctx.id, @token)
    assert :ok = PushDevices.unregister(ctx.scope, ctx.id)
    assert Repo.get!(PushDevice, ctx.id).user_id == other.user.id
    PushJob.run(input)
    refute_received {:apns, _, _}
  end

  test "a foreground check-in renews the lease even when the token is unchanged", ctx do
    yesterday = DateTime.add(DateTime.utc_now(), -1, :day)
    Repo.update_all(PushDevice, set: [updated_at: yesterday])
    assert :ok = PushDevices.register(ctx.scope, ctx.id, @token)
    assert DateTime.after?(Repo.get!(PushDevice, ctx.id).updated_at, yesterday)
  end

  test "renewal keeps a queued alert and protects the new token from a stale rejection", ctx do
    Repo.update_all(PushDevice, set: [updated_at: DateTime.add(DateTime.utc_now(), -6, :day)])
    original = Repo.get!(PushDevice, ctx.id)
    [input] = queue(notify(ctx.scope))
    assert :ok = PushDevices.register(ctx.scope, ctx.id, @second)
    PushDevices.invalidate(original)
    renewed = Repo.get!(PushDevice, ctx.id)
    assert DateTime.after?(renewed.updated_at, original.updated_at)
    assert renewed.inserted_at == original.inserted_at

    assert {:error, :conflict} =
             PushDevices.register(Scope.for_user(user_fixture()), ctx.id, @second)

    PushJob.run(input)
    assert_received {:apns, "/3/device/" <> @second, _}
  end

  test "a mid-send token rotation retries a rejected alert but never a successful one", ctx do
    other_id = Ecto.UUID.generate()
    :ok = PushDevices.register(ctx.scope, other_id, @second)

    {[rotating], [successful]} =
      Enum.split_with(queue(notify(ctx.scope)), &(&1["installation_id"] == ctx.id))

    next_token = String.duplicate("ef", 32)

    Process.put("/3/device/#{@second}", fn ->
      :ok = PushDevices.register(ctx.scope, other_id, String.duplicate("ab12", 16))
      Req.Response.new(status: 200)
    end)

    Process.put("/3/device/#{@token}", fn ->
      :ok = PushDevices.register(ctx.scope, ctx.id, next_token)
      Req.Response.new(status: 410)
    end)

    PushJob.run(successful)
    assert_received {:apns, "/3/device/" <> @second, _}
    assert_raise RuntimeError, ~r/to retry/, fn -> PushJob.run(rotating) end
    assert_received {:apns, "/3/device/" <> @token, _}
    assert Repo.get!(PushDevice, ctx.id).token == next_token

    PushJob.run(rotating)
    assert_received {:apns, "/3/device/" <> ^next_token, _}
    PushJob.run(successful)
    PushJob.run(rotating)
    refute_received {:apns, _, _}
  end

  test "an old 410 timestamp defers to a check-in during the request", ctx do
    [input] = queue(notify(ctx.scope))

    Process.put("/3/device/#{@token}", fn ->
      :ok = PushDevices.register(ctx.scope, ctx.id, @second)
      Req.Response.new(status: 410, body: %{"timestamp" => 1})
    end)

    assert_raise RuntimeError, ~r/to retry/, fn -> PushJob.run(input) end
    assert_received {:apns, "/3/device/" <> @token, _}
    PushJob.run(input)
    assert_received {:apns, "/3/device/" <> @second, _}
  end

  test "a large installation list continues on the push queue, one send per job", ctx do
    ids =
      for i <- 1..18 do
        id = Ecto.UUID.generate()
        :ok = PushDevices.register(ctx.scope, id, Base.encode16(<<i::256>>))
        id
      end

    n = notify(ctx.scope)
    {first, [continuation]} = Enum.split_with(queue(n), &Map.has_key?(&1, "installation_id"))
    assert length(first) == 16
    PushJob.run(continuation)
    refute_received {:apns, _, _}
    sends = Enum.reject(push_inputs(n), &Map.has_key?(&1, "after"))

    assert Enum.sort(sends) ==
             Enum.sort(
               for id <- [ctx.id | ids], do: %{"notification_id" => n.id, "installation_id" => id}
             )

    PushJob.run(hd(sends))
    assert_received {:apns, _, _}
    refute_received {:apns, _, _}
  end

  test "push alone sends a signed HTTP/2 alert to every enabled account, not the inbox", ctx do
    assert :ok = Catalog.validate!()
    assert Catalog.fetch!("members:joined").defaults.push == :off

    assert {:ok, _} =
             Notifications.update_preferences(ctx.scope, [
               %{kind: "members:added", channel: :in_app, delivery: :off}
             ])

    other = account_fixture()
    account_user_fixture(ctx.user, other)
    first = notify(ctx.scope)
    second = notify(account_scope_fixture(ctx.user, other))
    assert first.in_app == :off and first.email == :off
    assert Notifications.unread_count(ctx.scope) == 0
    DeliverJob.run(%{"ids" => [first.id, second.id]})
    refute_received {:apns, _, _}

    for {n, account} <- [{first, ctx.account}, {second, other}] do
      [input] = push_inputs(n)
      PushJob.run(input)
      assert_received {:apns, _, request}
      assert request.method == :post
      assert URI.to_string(request.url) == "https://api.sandbox.push.apple.com/3/device/#{@token}"
      assert Request.get_option(request, :connect_options)[:protocols] == [:http2]
      assert Request.get_header(request, "apns-topic") == ["test.app"]
      assert Request.get_header(request, "apns-push-type") == ["alert"]
      assert Request.get_header(request, "apns-collapse-id") == [n.id]
      ["bearer " <> jwt] = Request.get_header(request, "authorization")
      {true, claims, signature} = JOSE.JWT.verify_strict(ctx.public_key, ["ES256"], jwt)
      assert signature.fields["kid"] == "test-key"
      assert claims.fields["iss"] == "team"
      assert_in_delta claims.fields["iat"], System.system_time(:second), 5

      payload = Jason.decode!(request.body)

      assert payload["aps"]["alert"] == %{
               "title" => account.name,
               "body" => "You were added to an account"
             }

      assert payload["account_slug"] == account.slug
      assert payload["account_id"] == account.id
      assert payload["notification_id"] == n.id
      assert payload["path"] == "/dashboard/accounts/#{account.slug}"
    end

    DeliverJob.run(%{"ids" => [first.id, second.id]})

    for n <- [first, second] do
      [input] = push_inputs(n)
      PushJob.run(input)
    end

    refute_received {:apns, _, _}
  end

  @tag :capture_log
  test "transient failure only retries the failed installation, without blocking email", ctx do
    :ok = PushDevices.register(ctx.scope, Ecto.UUID.generate(), @second)

    {:ok, _} =
      Notifications.update_preferences(ctx.scope, [
        %{kind: "fixture:ping", channel: :push, delivery: :immediate}
      ])

    n = notify(ctx.scope, "fixture:ping")
    path = "/3/device/#{@second}"
    Process.put(path, Req.Response.new(status: 503))

    {[ok], [retry]} = Enum.split_with(queue(n), &(&1["installation_id"] == ctx.id))
    assert Repo.reload(n).email_sent_at
    assert_raise RuntimeError, ~r/to retry/, fn -> PushJob.run(retry) end
    assert_received {:apns, ^path, _}
    PushJob.run(ok)
    assert_received {:apns, _, _}
    Process.delete(path)
    PushJob.run(retry)
    assert_received {:apns, ^path, _}
    refute_received {:apns, _, _}
    assert Repo.reload(n).email_attempts == 1
  end

  test "an unexpired lease defers delivery; an expired one is reclaimed", ctx do
    n = notify(ctx.scope)

    Repo.insert!(%PushDelivery{
      notification_id: n.id,
      installation_id: ctx.id,
      lease_until: DateTime.add(DateTime.utc_now(), 60)
    })

    [input] = queue(n)
    assert_raise RuntimeError, ~r/to retry/, fn -> PushJob.run(input) end
    refute_received {:apns, _, _}
    Repo.update_all(PushDelivery, set: [lease_until: DateTime.add(DateTime.utc_now(), -1)])
    PushJob.run(input)
    assert_received {:apns, _, _}
  end

  test "an invalid response only unregisters the affected token", ctx do
    :ok = PushDevices.register(ctx.scope, Ecto.UUID.generate(), @second)

    Process.put(
      "/3/device/#{@token}",
      Req.Response.new(status: 400, body: Jason.encode!(%{"reason" => "BadDeviceToken"}))
    )

    Process.put("/3/device/#{@second}", Req.Response.new(status: 410, body: %{"timestamp" => 1}))
    Enum.each(queue(notify(ctx.scope)), &PushJob.run/1)
    assert_received {:apns, _, _}
    assert_received {:apns, _, _}
    assert [%{token: @second}] = Repo.all(PushDevice)
    Process.put("/3/device/#{@second}", Req.Response.new(status: 410))
    [input] = queue(notify(ctx.scope, "members:roles_changed"))
    PushJob.run(input)
    assert Repo.all(PushDevice) == []
  end

  test "expired alerts are skipped even for a device that was already registered", ctx do
    before = DateTime.add(DateTime.utc_now(), -2, :hour)
    Repo.update_all(PushDevice, set: [inserted_at: before])

    n =
      notification_fixture(ctx.user, ctx.account, %{
        kind: "members:added",
        channels: %{"push" => "immediate"},
        inserted_at: DateTime.add(before, 60)
      })

    assert [] = queue(n)
    refute_received {:apns, _, _}
  end

  test "a removed registration cannot receive a queued notification", ctx do
    [input] = queue(notify(ctx.scope))
    assert :ok = PushDevices.unregister(ctx.scope, ctx.id)
    PushJob.run(input)
    refute_received {:apns, _, _}
  end

  test "rechecks preferences, membership and read status before sending", ctx do
    muted = notify(ctx.scope)
    [muted_input] = queue(muted)

    {:ok, _} =
      Notifications.update_preferences(ctx.scope, [
        %{kind: muted.kind, channel: :push, delivery: :off}
      ])

    read = notify(ctx.scope, "members:roles_changed")
    [read_input] = queue(read)
    {:ok, 1} = Notifications.mark_read(ctx.scope, %{ids: [read.id]})
    PushJob.run(muted_input)
    PushJob.run(read_input)
    refute_received {:apns, _, _}

    other = account_fixture()
    membership = account_user_fixture(ctx.user, other)
    [locked] = queue(notify(account_scope_fixture(ctx.user, other)))
    Repo.update!(change(membership, locked_at: DateTime.utc_now()))
    PushJob.run(locked)
    refute_received {:apns, _, _}
  end

  test "rechecks the kind permission before delivery" do
    %{user: user, account: account, role: role} =
      member_with_custom_role(permissions: ["fixture:restricted"])

    scope = account_scope_fixture(user, account)
    :ok = PushDevices.register(scope, Ecto.UUID.generate(), @second)

    {:ok, _} =
      Notifications.update_preferences(scope, [
        %{kind: "fixture:restricted_ping", channel: :push, delivery: :immediate}
      ])

    [input] = queue(notify(scope, "fixture:restricted_ping"))
    Repo.delete_all(from rp in RolePermission, where: rp.role_id == ^role.id)
    PushJob.run(input)
    refute_received {:apns, _, _}
  end

  test "changing the APNs environment or removing config stops delivery", ctx do
    {:ok, config} = APNs.config()
    [first] = queue(notify(ctx.scope))
    [second] = queue(notify(ctx.scope, "members:roles_changed"))
    Application.put_env(:goodbase, APNs, Keyword.put(config, :environment, :production))
    PushJob.run(first)
    Application.delete_env(:goodbase, APNs)
    PushJob.run(second)
    refute_received {:apns, _, _}
    refute Map.has_key?(Catalog.fetch!("members:added").defaults, :push)
    assert {:error, :not_found} = PushDevices.register(ctx.scope, ctx.id, @token)
    assert :ok = PushDevices.unregister(ctx.scope, ctx.id)
    refute Repo.get(PushDevice, ctx.id)
  end
end
