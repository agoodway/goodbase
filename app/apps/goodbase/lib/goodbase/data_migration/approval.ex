defmodule GoodBase.DataMigration.Approval do
  @moduledoc """
  One immutable authorization per review, independent of batch revisions.
  A manual provider implements approval_inputs(run) returning {:ok, map}
  or {:error, :ineligible}. Supply a lowercase SHA-256 input_digest, a
  display-safe summary and financial boolean. Financial reviews also bind
  fence_revision and journal_watermark (the original reviewed watermark).
  Financial providers implement approval_granted(run, approval) and
  approval_revoked(run, approval), returning :ok under their ledger lock
  or an error to roll back the command. Check live journal drift and fence
  ownership inside the batch under that same lock.
  """
  use Ecto.Schema
  import Ecto.Query
  alias GoodBase.DataMigration.{Definition, Operations, Run, Store}
  alias GoodBase.Repo

  schema "data_migration_approvals" do
    field :run_id, :binary_id
    field :revision, :integer
    field :action, :string
    field :actor_id, :binary_id
    field :approved_at, :utc_datetime_usec
    field :expires_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec
    field :input_digest, :string
    field :financial, :boolean
    field :fence_revision, :integer
    field :journal_watermark, :string, redact: true
  end

  @type t :: %__MODULE__{}
  @binding [:input_digest, :financial, :fence_revision, :journal_watermark]

  @doc "Authorize the reviewed inputs through the same authenticated command as the dashboard."
  @spec authorize(term(), Run.t(), atom(), map()) :: Store.result(t())
  def authorize(scope, %Run{} = r, action, inputs) do
    Operations.command(scope, r.id, r.revision, {:authorize, action, inputs})
  end

  @doc "Latest approval, including revocation. Never fall back to a previous grant."
  @spec latest(binary()) :: t() | nil
  def latest(id),
    do:
      Repo.one(
        from a in __MODULE__, where: a.run_id == ^id, order_by: [desc: a.revision], limit: 1
      )

  @doc "Check eligibility under the runner's lock before claiming and again inside the batch."
  @spec verify(Run.t(), Definition.t()) :: :ok | {:error, :approval_required}
  def verify(r, d) do
    case check(r, d) do
      :ok -> :ok
      _ -> {:error, :approval_required}
    end
  end

  @doc "Check eligibility and distinguish broken financial preconditions from missing approval."
  @spec check(Run.t(), Definition.t()) ::
          :ok | {:error, :approval_required | {:precondition_failed, atom()}}
  def check(r, d) do
    with %__MODULE__{revoked_at: nil} = a <- latest(r.id),
         true <- a.action == to_string(action(d)),
         :gt <- DateTime.compare(a.expires_at, now()) do
      verify_binding(r, d, a)
    else
      _ -> {:error, :approval_required}
    end
  end

  defp verify_binding(r, d, a) do
    case review(r, d) do
      {:ok, inputs} ->
        if Map.take(a, @binding) == Map.take(inputs, @binding) do
          :ok
        else
          precondition_error(r, d, a)
        end

      _ ->
        precondition_error(r, d, a)
    end
  end

  defp precondition_error(r, d, %{financial: true} = a) do
    code =
      if function_exported?(d.module, :approval_failure, 2),
        do: d.module.approval_failure(r, a),
        else: :ineligible

    {:error, {:precondition_failed, code}}
  end

  defp precondition_error(_, _, _), do: {:error, :approval_required}

  @doc "Approval action for this definition, or nil for automatic work."
  @spec action(Definition.t() | nil) :: :cleanup | :manual | nil
  def action(%{phase: :cleanup}), do: :cleanup
  def action(%{trigger: :manual}), do: :manual
  def action(_), do: nil

  @doc "Collect current review inputs only from the compiled provider."
  @spec review(Run.t(), Definition.t() | nil) :: Store.result(map())
  def review(r, d) do
    cond do
      is_nil(action(d)) ->
        {:error, :ineligible}

      function_exported?(d.module, :approval_inputs, 1) ->
        normalize(d.module.approval_inputs(r))

      true ->
        normalize(
          {:ok,
           %{
             financial: false,
             input_digest: Definition.digest({d.checksum, d.desired_digest, r.deployment_id}),
             summary: d.owner
           }}
        )
    end
  end

  defp normalize({:ok, %{input_digest: hash, financial: financial, summary: summary} = inputs})
       when is_binary(hash) and is_binary(summary) and is_boolean(financial) do
    if Regex.match?(~r/\A[a-f0-9]{64}\z/, hash) and valid_fence?(inputs) do
      {:ok,
       Map.merge(
         %{fence_revision: nil, journal_watermark: nil},
         Map.take(inputs, [:summary | @binding])
       )}
    else
      {:error, :ineligible}
    end
  end

  defp normalize(_), do: {:error, :ineligible}
  defp valid_fence?(%{financial: false}), do: true

  defp valid_fence?(%{fence_revision: rev, journal_watermark: mark}),
    do: is_integer(rev) and rev >= 0 and is_binary(mark) and mark != ""

  defp valid_fence?(_), do: false

  @doc "Immutable fields checked at review and execution."
  @spec bound_fields(map()) :: map()
  def bound_fields(inputs), do: Map.take(inputs, @binding)

  @doc "Read the ledger clock for expiry and audit timestamps."
  @spec now() :: DateTime.t()
  def now do
    %{rows: [[time]]} = Repo.query!("SELECT clock_timestamp()")
    time
  end
end
