defmodule GoodBase.Search.Vectors.Manifest do
  @moduledoc "Immutable input identity and resumable ownership of paid embedding work."
  use Ecto.Schema
  import Ecto.Query
  alias GoodBase.Repo
  alias GoodBase.Search.Vectors.{Batch, Model}
  alias GoodBase.Spending.Ledger
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "paid_embedding_batches" do
    field :account_id, :binary_id
    field :user_id, :binary_id
    field :service_account_id, :binary_id
    field :service_generation, :integer
    field :grant_id, :binary_id
    field :generation, :integer
    field :expires_at, :utc_datetime_usec
    field :status, :string
    field :ceiling, {:array, :string}
    field :constraints, :map
    field :operation, :string
    field :execution_id, :binary_id
    field :purpose, :string
    field :payer_key, :string
    field :invocation_id, :binary_id
    field :model_id, :string
    field :model_signature, :binary
    field :manifest_digest, :binary
    field :lease_token, :binary_id
    field :lease_until, :utc_datetime_usec
    field :state, :string
  end

  @doc "Hashes an ordered input or model identity."
  def digest(value), do: :crypto.hash(:sha256, :erlang.term_to_binary(value, [:deterministic]))

  @doc "Creates a lease or recovers an identical expired query before reservation."
  def create(m, attrs, texts, op) do
    b = struct!(__MODULE__, attrs)
    now = Ledger.now()

    manifest = %{
      b
      | model_id: m.id,
        model_signature: digest(Model.signature(m)),
        operation: op,
        manifest_digest: digest(texts),
        lease_token: Ecto.UUID.generate(),
        lease_until: DateTime.add(now, 300),
        state: "leased"
    }

    row =
      Repo.insert!(manifest,
        on_conflict: :nothing,
        conflict_target: [:payer_key, :purpose, :invocation_id],
        returning: true
      )

    if row.id && live(row.id), do: {:ok, row}, else: reclaim(manifest)
  end

  defp reclaim(%{purpose: "query"} = request) do
    Repo.transact(fn ->
      prior =
        Repo.one(
          from b in __MODULE__,
            where:
              b.payer_key == ^request.payer_key and b.purpose == "query" and
                b.invocation_id == ^request.invocation_id and b.state == "leased" and
                b.lease_until <= fragment("clock_timestamp()"),
            lock: "FOR UPDATE SKIP LOCKED"
        )

      identity =
        ~w(account_id user_id service_account_id service_generation grant_id generation expires_at status ceiling constraints operation model_id model_signature manifest_digest)a

      if prior && Map.take(prior, identity) == Map.take(request, identity) && unsent?(prior) do
        {:ok, renew(prior)}
      else
        {:error, :duplicate}
      end
    end)
  end

  defp reclaim(_), do: {:error, :duplicate}

  @doc "True only if the lease has never reserved a spending call."
  def unsent?(%{execution_id: nil}), do: true

  def unsent?(b),
    do:
      not Repo.exists?(
        from c in "spending_calls", where: c.execution_id == type(^b.execution_id, :binary_id)
      )

  @doc "A cancelled reservation never acquired a send claim, but its effect cannot be reused."
  def releasable?(%{execution_id: nil}), do: true

  def releasable?(b),
    do:
      not Repo.exists?(
        from c in "spending_calls",
          where: c.execution_id == type(^b.execution_id, :binary_id) and c.state != "cancelled"
      )

  defp renew(b) do
    Repo.update!(
      Ecto.Changeset.change(b,
        lease_token: Ecto.UUID.generate(),
        lease_until: DateTime.add(Ledger.now(), 300)
      )
    )
  end

  @doc "Claims one expired lease without changing its manifest."
  def resume(model_id, purpose) do
    from(b in __MODULE__,
      where:
        b.model_id == ^model_id and b.purpose == ^purpose and b.state == "leased" and
          b.lease_until <= fragment("clock_timestamp()"),
      order_by: b.lease_until,
      limit: 1,
      lock: "FOR UPDATE SKIP LOCKED"
    )
    |> Repo.one()
    |> case do
      nil ->
        nil

      b ->
        renew(b)
    end
  end

  @doc "Finds an unexpired lease using primary database time."
  def live(id) do
    Repo.one(
      from b in __MODULE__,
        where:
          b.id == ^id and b.state == "leased" and b.lease_until > fragment("clock_timestamp()")
    )
  end

  @doc "Checks the registered model, operation and active input versions."
  def current?(b) do
    states = if b.purpose == "query", do: ["active"], else: ["active", "recovering", "staged"]

    with {:ok, m} <- Model.fetch(b.model_id, states),
         true <- digest(Model.signature(m)) == b.model_signature,
         {:spending, paths} <- m.billing,
         true <- paths[if(b.user_id, do: :interactive, else: :background)] == b.operation do
      b.purpose not in ["index", "reembed", "rollback"] or
        match?({:ok, [_ | _]}, Batch.reload(m, b))
    else
      _ -> false
    end
  end

  @doc "Checks the request against the current lease and input digest."
  def matches?(%{batch_id: id, model_id: model, inputs: texts}) do
    {token, _} = Process.get({GoodBase.Search.Vectors.Paid, id}, {nil, nil})

    case live(id) do
      %{lease_token: ^token, model_id: ^model} = b ->
        b.manifest_digest == digest(texts) and current?(b)

      _ ->
        false
    end
  end

  def matches?(_), do: false

  @doc "Pins one Spending execution for the life of the batch."
  def bind(b, execution_id) do
    owned(b)
    |> where([x], is_nil(x.execution_id) or x.execution_id == ^execution_id)
    |> Repo.update_all(set: [execution_id: execution_id])
  end

  @doc "Transitions only the current lease holder to a terminal state."
  def finish(b, state) do
    {count, _} =
      Repo.update_all(owned(b), set: [state: state, lease_token: nil, lease_until: nil])

    count == 1
  end

  defp owned(b) do
    from x in __MODULE__,
      where:
        x.id == ^b.id and x.lease_token == ^b.lease_token and x.state == "leased" and
          x.lease_until > fragment("clock_timestamp()")
  end
end
