defmodule GoodBase.Support.Paid.Turn do
  @moduledoc "Durable support trigger, principal binding and domain checkpoints."
  use Ecto.Schema
  import Ecto.Query
  alias GoodBase.Accounts.{Account, Scope, User}
  alias GoodBase.{Authorization, Repo, Spending}
  alias GoodBase.Spending.{Coverage, Gate, Ledger, Operation}
  alias GoodBase.Support.{Message, ResponderRunner, Session}
  alias GoodBase.Support.Paid.{Authority, GrokAdapter}

  @heartbeat_ms 30_000
  @stale_seconds 120

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "support_paid_turns" do
    field :trigger_id, :binary_id
    field :session_id, :binary_id
    field :account_id, :binary_id
    field :user_id, :binary_id
    field :service_account_id, :binary_id
    field :service_generation, :integer
    field :operation, :string
    field :execution_id, :binary_id
    field :grant_id, :binary_id
    field :generation, :integer
    field :ceiling, {:array, :string}
    field :purpose, :string, default: "support_reply"
    field :constraints, :map
    field :status, :string
    field :expires_at, :utc_datetime_usec
    field :state, :string, default: "running"
    field :round, :integer, default: 0
    field :progress, :map, default: %{}
    timestamps(type: :utc_datetime_usec)
  end

  @doc "Resolves the billing mode and binds each trigger to its durable principal."
  def prepare(trigger, %{opts: opts, session: session}) do
    case opts[:billing] do
      :free -> {:ok, nil}
      nil -> legacy(session, opts)
      {:spending, paths} when is_list(paths) -> start(trigger, session, paths, opts)
      _ -> {:error, :invalid_billing}
    end
  end

  defp legacy(session, opts) do
    require Logger
    Logger.warning("Support Grok has no billing classification")
    sponsor = get_in(opts, [:sponsors, :accountless, :account_id])

    if Coverage.required?(session.account_id || sponsor),
      do: {:error, :unclassified},
      else: {:ok, nil}
  end

  defp start(trigger, session, paths, opts) do
    turn = %__MODULE__{
      trigger_id: trigger.id,
      session_id: session.id,
      user_id: session.user_id,
      account_id: session.account_id
    }

    with :ok <- GrokAdapter.options(opts),
         {:ok, bound} <- bind(turn, paths, opts),
         {:ok, op} <- Operation.normalize(bound.operation, Gate.operation(bound.operation)),
         true <- registered?(bound, op),
         {:ok, row} <- persist(bound),
         {:ok, scope} <- scope(row),
         {:ok, id} <- Spending.open(scope, row.operation, row.id, op[:authority]) do
      Repo.update_all(from(t in __MODULE__, where: t.id == ^row.id and is_nil(t.execution_id)),
        set: [execution_id: id]
      )

      {:ok, %{turn: row, scope: scope, execution_id: id}}
    else
      :completed -> :completed
      :in_progress -> :in_progress
      _ -> {:error, :unavailable}
    end
  end

  defp registered?(row, op) do
    {permission, authority} =
      if row.user_id, do: {"support:create", nil}, else: {"support:paid_reply", Authority}

    op.category == "support" and op.adapter == GrokAdapter and op.permission == permission and
      op[:authority] == authority
  end

  defp bind(%{user_id: user, account_id: account} = turn, paths, _)
       when is_binary(user) and is_binary(account),
       do: {:ok, %{turn | operation: paths[:member]}}

  defp bind(%{user_id: nil} = turn, paths, opts) do
    with %{account_id: payer, service_account_id: service, generation: gen} <-
           opts[:sponsors][turn.account_id || :accountless],
         true <- is_nil(turn.account_id) or turn.account_id == payer do
      {:ok,
       %{
         turn
         | operation: paths[:service],
           account_id: payer,
           service_account_id: service,
           service_generation: gen,
           grant_id: Ecto.UUID.generate(),
           generation: 1,
           ceiling: ["support:paid_reply"],
           status: "active",
           expires_at: DateTime.add(Ledger.now(), 900),
           constraints: %{
             "session_id" => turn.session_id,
             "operation" => paths[:service],
             "account_id" => turn.account_id
           }
       }}
    else
      _ -> {:error, :forbidden}
    end
  end

  defp bind(_, _, _), do: {:error, :forbidden}

  defp persist(turn) do
    Repo.insert!(turn, on_conflict: :nothing, conflict_target: [:trigger_id])
    row = Repo.get_by!(__MODULE__, trigger_id: turn.trigger_id)

    keys =
      ~w(session_id account_id user_id service_account_id service_generation operation constraints)a

    cond do
      row.state == "completed" -> :completed
      Map.take(turn, keys) != Map.take(row, keys) -> {:error, :conflict}
      active?(row) -> :in_progress
      true -> {:ok, row}
    end
  end

  # Expiry permits review only. A pending effect is never reclaimed or sent again.
  defp active?(row) do
    "pending" in Map.values(row.progress) and
      DateTime.diff(Ledger.now(), row.updated_at) < @stale_seconds
  end

  defp scope(%{user_id: nil} = row) do
    Authorization.load_execution_scope(
      row.account_id,
      {:service_account, row.service_account_id, row.service_generation},
      {:support_paid, row.id}
    )
  end

  defp scope(row),
    do:
      Authorization.load_scope(
        Scope.for_user(Repo.get!(User, row.user_id)),
        Repo.get!(Account, row.account_id)
      )

  @doc "Checks ownership and holds the session against takeover through the spending transaction."
  def live?(turn) do
    with %{state: "running"} <- turn,
         %Session{} = session <-
           Repo.one(from s in Session, where: s.id == ^turn.session_id, lock: "FOR SHARE"),
         %Message{sender_type: :customer, visibility: :public} = trigger <-
           Repo.get_by(Message, id: turn.trigger_id, session_id: session.id),
         true <-
           session.user_id == turn.user_id and trigger.sender_user_id in [nil, session.user_id],
         true <-
           session.account_id ==
             if(turn.user_id, do: turn.account_id, else: turn.constraints["account_id"]) do
      ResponderRunner.paid_eligible?(session, trigger)
    else
      _ -> false
    end
  end

  @doc "Marks the trigger complete inside the final session transaction."
  def complete!(trigger_id) do
    if match?({:spending, _}, Application.get_env(:goodbase_support, :responder, [])[:billing]) do
      case Repo.get_by(__MODULE__, trigger_id: trigger_id) do
        nil -> :ok
        %{state: "completed"} -> Repo.rollback(:discarded_takeover)
        row -> Repo.update!(Ecto.Changeset.change(row, state: "completed"))
      end
    end
  end

  @doc "Claims a step once and returns stored outcomes on replay."
  def step(%{turn: turn, scope: scope}, round, key, fun) do
    with :ok <- GrokAdapter.authorize(scope, turn.id),
         {:ok, _} <-
           Authorization.authorize(
             scope,
             if(turn.user_id, do: "support:create", else: "support:paid_reply")
           ),
         {:ok, value} <- checkpoint(turn.id, round, key, :claim) do
      resume(value, turn.id, round, key, fun)
    else
      _ -> {:error, :unavailable}
    end
  end

  defp resume(:claimed, id, round, key, fun) do
    worker = self()

    {:ok, heartbeat} =
      Task.Supervisor.start_child(GoodBase.Support.ResponderTaskSupervisor, fn ->
        renew(Process.monitor(worker), id, key)
      end)

    try do
      with {:ok, result} <- fun.() do
        checkpoint(id, round, key, {:save, result})
      end
    after
      send(heartbeat, :stop)
    end
  end

  defp resume(:in_progress, _, _, _, _), do: :in_progress
  defp resume(%{"result" => result}, _, _, _, _), do: {:ok, result}
  defp resume(_, _, _, _, _), do: {:error, :review_required}

  defp renew(ref, id, key) do
    receive do
      :stop -> :ok
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      @heartbeat_ms ->
        pending =
          from t in __MODULE__,
            where:
              t.id == ^id and t.state == "running" and
                fragment("? ->> ?::text = 'pending'", t.progress, ^key),
            update: [set: [updated_at: fragment("timezone('UTC', clock_timestamp())")]]

        if {1, nil} == Repo.update_all(pending, []), do: renew(ref, id, key)
    end
  end

  defp pending_status(row), do: if(active?(row), do: :in_progress, else: :abandoned)

  defp checkpoint(id, round, key, action) do
    Repo.transaction(fn ->
      row = Repo.one!(from t in __MODULE__, where: t.id == ^id, lock: "FOR UPDATE")
      if row.state != "running", do: Repo.rollback(:closed)

      case {action, row.progress[key]} do
        {:claim, nil} -> write(row, round, key, "pending", :claimed)
        {:claim, "pending"} -> pending_status(row)
        {:claim, existing} -> existing
        {{:save, result}, "pending"} -> write(row, round, key, %{"result" => result}, result)
        _ -> Repo.rollback(:conflict)
      end
    end)
  end

  defp write(row, round, key, value, result) do
    Repo.update!(
      Ecto.Changeset.change(row,
        updated_at: Ledger.now(),
        round: round,
        progress: Map.put(row.progress, key, value)
      )
    )

    result
  end
end
