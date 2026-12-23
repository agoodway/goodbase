defmodule GoodBase.CDC.Test do
  use GoodBase.DataCase, async: false
  import GoodBase.CDC
  import GoodBase.AuthorizationFixtures
  alias GoodBase.CDC.{Capture, Change, Dispatcher, Manifest, Permissions, Recovery}
  alias GoodBase.Umbrella.MixProject
  alias WalEx.Changes.Transaction

  def validate!(_, _), do: :ok
  def recovery, do: :manual

  def deliver(change, _) do
    case change["change_index"] do
      0 -> {:error, :offline}
      _ -> :ok
    end
  end

  defp opts do
    [
      stream: "shop",
      slot_name: "shop_slot",
      publication: "shop_pub",
      destinations: [out: __MODULE__],
      tables: %{
        "public.orders" => [
          account_column: "account_id",
          key: ["id"],
          operations: [insert: [fields: ["id"], routes: [out: [fields: []]]]]
        ]
      }
    ]
  end

  test "umbrella migrations and release follow CDC selection" do
    root = Path.expand("../../..", __DIR__)
    vars = ~w(GOODBASE_APPS GOODBASE_EXCLUDE_APPS)
    saved = Map.take(System.get_env(), vars)

    try do
      System.delete_env("GOODBASE_EXCLUDE_APPS")

      for included <- [true, false] do
        apps =
          if included, do: "goodbase,goodbase_web,goodbase_cdc", else: "goodbase,goodbase_web"

        System.put_env("GOODBASE_APPS", apps)
        project = File.cd!(root, &MixProject.project/0)

        assert project[:aliases][:"ecto.migrate"] == ["goodbase.migrate"]
        assert project[:aliases][:"ecto.rollback"] == ["goodbase.rollback"]

        assert Keyword.has_key?(project[:releases][:goodbase][:applications], :goodbase_cdc) ==
                 included
      end
    after
      Enum.each(vars, &System.delete_env/1)
      System.put_env(saved)
    end
  end

  # Ecto runs handlers in the querying process, so this skips background queries.
  def observe(_, _, metadata, parent) do
    if self() == parent, do: send(parent, {:query, metadata})
  end

  test "internal SQL does not expose projections to Repo telemetry" do
    handler = make_ref()
    :telemetry.attach(handler, [:goodbase, :repo, :query], &__MODULE__.observe/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)
    Repo.query!("SELECT 1")
    assert_received {:query, _}
    query("SELECT $1::text", ["SECRET_SENTINEL"])
    refute_received {:query, _}
  end

  test "an empty pgoutput commit has no row LSN and creates no receipt" do
    before_count = query("SELECT count(*) FROM cdc_receipts").rows

    assert :ok =
             Capture.process_all(%Transaction{changes: [], commit_timestamp: DateTime.utc_now()})

    assert query("SELECT count(*) FROM cdc_receipts").rows == before_count
  end

  test "default off and projection contract" do
    assert Supervisor.which_children(GoodBase.CDC.Supervisor) == []
    assert :ok = Manifest.routes!(opts())

    for route <- [[], [fields: ["*"]], [fields: ["private"]]] do
      assert_raise ArgumentError, fn ->
        Manifest.routes!(
          put_in(opts(), [:tables, "public.orders", :operations, :insert, :routes, :out], route)
        )
      end
    end

    {spec, rest} = Map.pop!(opts()[:tables], "public.orders")
    assert :ok = Manifest.routes!(put_in(opts()[:tables], Map.put(rest, "public.vaults", spec)))

    assert_raise ArgumentError, fn ->
      Manifest.routes!(put_in(opts()[:tables], Map.put(rest, "public.vault_key_checks", spec)))
    end

    assert %{"id" => nil} = Change.project(%{"id" => nil, "private" => 1}, ["id"])
    assert_raise RuntimeError, fn -> Change.project(%{"id" => :unchanged_toast}, ["id"]) end
    assert_raise MatchError, fn -> Change.account(%{"a" => "invalid"}, "a") end
  end

  defp seed(account) do
    query("INSERT INTO cdc_streams VALUES ('shop','{}','0/1',now())")
    query("INSERT INTO cdc_receipts(stream,lsn,shape) VALUES ('shop','1/0','x')")

    for i <- 0..2 do
      query("INSERT INTO cdc_changes VALUES ('shop','1/0',$1,$2)", [i, %{"change_index" => i}])

      [[id]] =
        query(
          """
          INSERT INTO cdc_work(stream,lsn,ordinal,destination,account_id,adapter,revision,route,fields,ordering_key)
          VALUES ('shop','1/0',$1,'out',$2::text::uuid,$3,'x','{}','{}',$4) RETURNING id
          """,
          [i, account, to_string(__MODULE__), if(i == 2, do: "b", else: "a")]
        ).rows

      id
    end
  end

  setup do
    original = Application.get_env(:goodbase, :extra_permission_features, [])

    Application.put_env(
      :goodbase,
      :extra_permission_features,
      Keyword.put(original, :cdc, Permissions)
    )

    on_exit(fn -> Application.put_env(:goodbase, :extra_permission_features, original) end)
    :ok
  end

  defp member do
    %{user: user, account: account} =
      member_with_custom_role(permissions: ~w(cdc:view cdc:replay cdc:manage))

    account_scope_fixture(user, account)
  end

  test "purge bounds each transaction and leaves unresolved work intact" do
    seed(member().account.id)
    query("INSERT INTO cdc_changes SELECT 'shop','1/0',i,'{}' FROM generate_series(3,1003) i")
    assert %{num_rows: 1000} = Dispatcher.purge(0)
    assert %{num_rows: removed} = Dispatcher.purge(0)
    assert removed in 1..1000
    assert [[3]] = query("SELECT count(*) FROM cdc_changes WHERE stream='shop'").rows
    assert [[3]] = query("SELECT count(*) FROM cdc_work WHERE stream='shop'").rows
  end

  test "quarantine blocks only one key and account replay stays scoped" do
    owner = member()
    foreign = member()
    [id | _] = seed(owner.account.id)
    assert :failed = Dispatcher.once([attempts: 1] ++ opts())
    assert :complete = Dispatcher.once(opts())
    assert :idle = Dispatcher.once(opts())
    assert {:ok, [[^id | _]]} = Recovery.failed(owner)
    assert {:ok, []} = Recovery.failed(owner, id)
    assert {:ok, []} = Recovery.failed(foreign)
    assert {:ok, :unavailable} = Recovery.replay(foreign, id, "INC-1")
    assert {:error, :unauthorized} = Recovery.discard(owner, id, "INC-1", :confirm)
    assert {:ok, :ok} = Recovery.replay(owner, id, "INC-1")
    assert :failed = Dispatcher.once([attempts: 1] ++ opts())
    admin = admin(owner)
    assert {:error, :confirmation_required} = Recovery.discard(admin, id, "INC-1", false)
    assert {:ok, :ok} = Recovery.discard(admin, id, "INC-1", :confirm)
    assert :complete = Dispatcher.once(opts())
    assert [[3]] = query("SELECT count(*) FROM cdc_audit").rows
    query("UPDATE cdc_work SET finished_at=now()-interval '25 hours' WHERE stream='shop'")
    Dispatcher.purge(24)
    assert [] = query("SELECT FROM cdc_work WHERE stream='shop'").rows
    assert [[1]] = query("SELECT count(*) FROM cdc_receipts WHERE stream='shop'").rows
  end

  defp admin(scope) do
    query("UPDATE users SET superadmin=true WHERE id=$1::text::uuid", [scope.user.id])
    put_in(scope.user.superadmin, true)
  end

  test "gaps remain open until each destination has an explicit disposition" do
    admin = admin(member())
    seed(admin.account.id)
    old = Application.fetch_env!(:goodbase_cdc, GoodBase.CDC)
    Application.put_env(:goodbase_cdc, GoodBase.CDC, opts())
    on_exit(fn -> Application.put_env(:goodbase_cdc, GoodBase.CDC, old) end)
    assert {:ok, id} = Recovery.open(admin, "1/1", nil, "INC-2", :confirm)
    assert {:ok, :unavailable} = Recovery.close(admin, id, "INC-2", :confirm)
    assert {:ok, [[^id | _]]} = Recovery.gaps(admin)

    assert {:ok, :ok} =
             Recovery.resolve(
               admin,
               {id, "out", "public.orders", "insert"},
               :loss_accepted,
               "INC-2",
               :confirm
             )

    assert {:ok, :ok} = Recovery.close(admin, id, "INC-2", :confirm)
    assert {:ok, []} = Recovery.gaps(admin)
    assert [[3]] = query("SELECT count(*) FROM cdc_work WHERE stream='shop'").rows
  end
end
