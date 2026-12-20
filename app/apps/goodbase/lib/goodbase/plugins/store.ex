defmodule GoodBase.Plugins.Store do
  @moduledoc false
  import Ecto.Query
  alias GoodBase.Accounts.Account
  alias GoodBase.Plugins.{Binding, Installation}
  alias GoodBase.Repo

  @doc "Counts active opt-ins and managed assignments."
  def assignments(_, :installation), do: 0

  def assignments(id, mode),
    do:
      Repo.aggregate(
        from(b in Binding, where: b.enabled and b.mode == ^mode and b.plugin_id == ^id),
        :count
      )

  @doc "Reads deployment authority without fetching settings or credentials."
  def policy(id) do
    Repo.one(
      from i in Installation,
        where: i.plugin_id == ^id,
        select: map(i, [:mode, :contract_id, :status])
    )
  end

  @doc "Loads the authoritative host record or its revision-zero initial state."
  def installation(id) do
    Repo.get(Installation, id, log: false, telemetry_event: nil) ||
      %Installation{plugin_id: id, mode: :installation}
  end

  @doc "Reads one account binding, representing absence at revision zero."
  def get(account, id, lock \\ false) do
    query = from b in Binding, where: b.account_id == ^account and b.plugin_id == ^id

    Repo.one(if(lock, do: lock(query, "FOR UPDATE"), else: query),
      log: false,
      telemetry_event: nil
    ) ||
      %Binding{account_id: account, plugin_id: id}
  end

  @doc "Loads management rows without exposing versions to query instrumentation."
  def inventory(account) do
    Repo.all(from(b in Binding, where: b.account_id == ^account),
      log: false,
      telemetry_event: nil
    )
  end

  @doc "Reads enabled descriptors without settings or secret references."
  def rows(account) do
    Repo.all(
      from(b in Binding,
        where: b.account_id == ^account and b.enabled,
        select:
          struct(b, [
            :id,
            :mode,
            :source_generation,
            :account_id,
            :plugin_id,
            :contract_id,
            :settings_version,
            :generation,
            :revision,
            :capabilities,
            :enabled
          ])
      ),
      log: false
    )
  end

  @doc "Holds the installation policy stable through this transaction."
  def installation_lock do
    if Repo.in_transaction?(),
      do:
        Repo.query!(
          "SELECT pg_advisory_xact_lock_shared(hashtextextended('goodbase:installations',0))"
        )

    :ok
  end

  @doc "Serializes host changes against all plugin use."
  def host_lock, do: try_host_lock(50)

  defp try_host_lock(0), do: {:error, :unavailable}

  defp try_host_lock(attempts) do
    case Repo.query!(
           "SELECT pg_try_advisory_xact_lock(hashtextextended('goodbase:installations',0))"
         ).rows do
      [[true]] ->
        :ok

      [[false]] ->
        Process.sleep(20 + :rand.uniform(40))
        try_host_lock(attempts - 1)
    end
  end

  @doc "Checks account status and acquires shared locks in a write transaction."
  def access(account) do
    installation_lock()
    query = from a in Account, where: a.id == ^account, select: a.status
    tx = Repo.in_transaction?()

    case Repo.one(if(tx, do: lock(query, "FOR SHARE"), else: query)) do
      nil ->
        {:error, :stale_binding}

      :suspended ->
        {:error, {:unavailable, :suspended}}

      :active when tx ->
        Repo.query!(
          "SELECT pg_advisory_xact_lock_shared(hashtextextended($1,0)), set_config('goodbase.plugin_read','on',true)",
          ["goodbase:plugins:" <> account]
        )

        :ok

      :active ->
        :ok
    end
  end

  @doc "Serializes activation and rule reservations after the account access lock."
  def exclusive(account) do
    installation_lock()

    case Repo.query!("SELECT current_setting('goodbase.plugin_read',true)").rows do
      [["on"]] ->
        {:error, :invalid_state}

      _ ->
        Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1,0))", [
          "goodbase:plugins:" <> account
        ])

        :ok
    end
  end

  @doc "Reports temporary repository failures without exposing driver details."
  def safe(fun) do
    if Process.whereis(Repo), do: fun.(), else: {:error, {:unavailable, :database}}
  rescue
    e in RuntimeError ->
      if Process.whereis(Repo),
        do: reraise(e, __STACKTRACE__),
        else: {:error, {:unavailable, :database}}

    _ in [
      DBConnection.ConnectionError,
      Postgrex.Error,
      Ecto.NoResultsError,
      DBConnection.OwnershipError
    ] ->
      {:error, {:unavailable, :database}}
  catch
    :exit, _ -> {:error, {:unavailable, :database}}
  end
end
