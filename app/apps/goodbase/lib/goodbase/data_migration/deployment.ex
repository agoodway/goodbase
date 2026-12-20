defmodule GoodBase.DataMigration.Deployment do
  @moduledoc "Immutable identity of a coordinated rollout. The release guard verifies external evidence before admission."
  use Ecto.Schema
  import Ecto.Query, only: [from: 2]
  alias GoodBase.Repo

  @fields ~w(environment deployment_id generation digest plugin_fingerprint build_id plan_digest)a
  schema "data_migration_deployments" do
    field :environment, :string
    field :deployment_id, :string
    field :generation, :integer
    field :digest, :string
    field :plugin_fingerprint, :string
    field :build_id, :string
    field :plan_digest, :string
    field :inserted_at, :utc_datetime_usec, read_after_writes: true
  end

  @doc "Validate all seven identity fields, including the OCI digest and both packaged hashes."
  @spec valid?(term()) :: boolean()
  def valid?(%{
        environment: env,
        deployment_id: id,
        generation: gen,
        digest: "sha256:" <> image,
        plugin_fingerprint: plugins,
        build_id: build,
        plan_digest: plan
      })
      when is_integer(gen) and gen > 0 and gen <= 9_223_372_036_854_775_807 do
    Enum.all?(
      [env, id, build],
      &(is_binary(&1) and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._:-]{0,254}\z/, &1))
    ) and
      Enum.all?(
        [image, plugins, plan],
        &(is_binary(&1) and Regex.match?(~r/\A[a-f0-9]{64}\z/, &1))
      )
  end

  def valid?(_), do: false

  @doc "Return the most recently admitted generation for an environment."
  @spec current(binary()) :: t() | nil
  def current(environment),
    do:
      Repo.one(
        from d in __MODULE__,
          where: d.environment == ^environment,
          order_by: [desc: d.generation],
          limit: 1
      )

  @type t :: %__MODULE__{}
  @doc "Serialize admission against all in-flight commits, including first deployment."
  @spec lock(binary(), :read | :write) :: :ok
  def lock(environment, mode) do
    key = "goodbase.data_migrations:" <> environment

    case mode do
      :write -> Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1,0))", [key])
      :read -> Repo.query!("SELECT pg_advisory_xact_lock_shared(hashtextextended($1,0))", [key])
    end

    :ok
  end

  @doc "Extract only the immutable deployment fields."
  @spec identity(map()) :: map()
  def identity(intent), do: Map.take(intent, @fields)

  @doc "Insert a verified intent or return the exact retry inside the admission transaction."
  @spec admit(map()) :: {:ok, t()} | {:error, atom()}
  def admit(intent) do
    lock(intent.environment, :write)
    current = current(intent.environment)

    cond do
      current && current.generation > intent.generation ->
        {:error, :stale_deployment}

      current && identity(current) == identity(intent) ->
        {:ok, current}

      conflict?(intent) ->
        {:error, :deployment_conflict}

      financial_fence?() ->
        {:error, :financial_fence}

      unresolved_effect?(intent.environment) ->
        {:error, :unresolved_effect}

      true ->
        {:ok, Repo.insert!(struct!(__MODULE__, identity(intent)))}
    end
  end

  defp financial_fence? do
    Repo.query!("SELECT to_regclass('spending_category_fence') IS NOT NULL").rows == [[true]] and
      Repo.exists?(from f in "spending_category_fence", where: not is_nil(f.approval_id))
  end

  defp conflict?(intent) do
    Repo.exists?(
      from d in __MODULE__,
        where:
          d.environment == ^intent.environment and
            (d.generation == ^intent.generation or d.deployment_id == ^intent.deployment_id)
    )
  end

  defp unresolved_effect?(environment) do
    Repo.exists?(
      from e in "data_migration_effects",
        join: r in "data_migration_runs",
        on: r.id == e.run_id,
        join: d in __MODULE__,
        on: d.id == r.deployment_id,
        where: d.environment == ^environment and e.state in ["sending", "needs_review"]
    )
  end
end
