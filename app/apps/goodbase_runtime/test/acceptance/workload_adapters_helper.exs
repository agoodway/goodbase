defmodule GoodBase.Runtime.WorkloadAdapters do
  @moduledoc false
  import ExUnit.Assertions
  import GoodBase.AccountsFixtures
  alias GoodBase.Repo

  # `unit` belongs to the registry. A frozen run's manifest is a closed contract.
  def manifest(plan, samples) do
    %{schema: "gb.runtime.manifest.v1", workload: Map.delete(plan, "unit"), samples: samples}
  end

  def result(id, confirmation, database) when database in [true, false, :unknown] do
    browser = Map.fetch!(%{"ok" => true, "failed" => false, "unknown" => nil}, confirmation)

    evidence = %{
      observation_id: id,
      browser: browser,
      database: if(database != :unknown, do: database)
    }

    outcome =
      cond do
        browser == false or database == false -> "failed"
        browser == true and database == true -> "ok"
        true -> "unknown"
      end

    {%{observation_id: id, outcome: outcome}, evidence}
  end

  def fixture("admin.utc.v1"), do: {&record_saves/1, &admin/0}
  def fixture("member.two_unread.v1"), do: {&setup_inbox/1, fn -> inbox(2, false) end}
  def fixture("member.twelve_unread.control.v1"), do: {&setup_batch/1, fn -> inbox(12, true) end}

  def oracle("flash.selected.repo.v1") do
    fn account -> match?(%{time_zone: "America/Chicago"}, Repo.reload(account)) end
  end

  def oracle("empty.read_at.repo.v1"), do: fn {rows, nil} -> all_read?(rows) end

  def oracle("empty.read_at.scoped.v1") do
    fn {rows, control} when not is_nil(control) ->
      all_read?(rows) and match?(%{read_at: nil}, Repo.reload(control))
    end
  end

  defp all_read?([_ | _] = rows) do
    Enum.all?(rows, &match?(%{read_at: %DateTime{}}, Repo.reload(&1)))
  end

  defp record_saves(delay?) do
    delay = if delay?, do: "PERFORM pg_sleep(0.15);", else: "NULL;"

    Repo.query!("CREATE TEMP TABLE saves (seq serial, zone text)")

    Repo.query!("""
    CREATE FUNCTION pg_temp.record_save() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF NEW.time_zone = 'America/Chicago' THEN #{delay} END IF;
      INSERT INTO saves(zone) VALUES (NEW.time_zone);
      RETURN NEW;
    END $$
    """)

    Repo.query!("""
    CREATE TRIGGER record_save AFTER UPDATE OF time_zone ON accounts
    FOR EACH ROW EXECUTE FUNCTION pg_temp.record_save()
    """)
  end

  defp setup_batch(false),
    do: GoodBase.NotificationsFixtures.install_fixture_source()

  defp setup_inbox(delay?) do
    GoodBase.NotificationsFixtures.install_fixture_source()
    delay = if delay?, do: "PERFORM pg_sleep(0.15);", else: "NULL;"

    Repo.query!("""
    CREATE FUNCTION pg_temp.delay_read() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      #{delay}
      RETURN NULL;
    END $$
    """)

    Repo.query!("""
    CREATE TRIGGER delay_read AFTER UPDATE OF read_at ON notifications
    FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.delay_read()
    """)
  end

  defp admin do
    user = user_fixture()
    account = account_fixture()
    account_user_fixture(user, account, :admin)
    assert account.time_zone == "Etc/UTC"

    {%{
       user: user,
       path: "/dashboard/accounts/#{account.slug}/settings",
       account: account.id
     }, account}
  end

  defp inbox(unread, control?) do
    user = user_fixture()
    account = account_fixture()
    account_user_fixture(user, account, :member)

    rows =
      for _ <- 1..unread, do: GoodBase.NotificationsFixtures.notification_fixture(user, account)

    assert Enum.all?(rows, &is_nil(&1.read_at))

    control =
      if control? do
        other = user_fixture()
        account_user_fixture(other, account, :member)
        GoodBase.NotificationsFixtures.notification_fixture(other, account)
      end

    fixture = %{
      user: user,
      unread: unread,
      path: "/dashboard/accounts/#{account.slug}/notifications?status=eq.unread",
      account: account.id
    }

    {fixture, {rows, control}}
  end
end
