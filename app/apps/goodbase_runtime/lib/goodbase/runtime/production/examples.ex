defmodule GoodBase.Runtime.Production.Examples do
  @moduledoc """
  What the unit page reads: one account's retained examples of an operation,
  one example in detail, and how many slow or failed events were skipped.

  Every example comes through `Reads`, so each read is checked, limited and
  recorded in the ledger. Skipped counts hold no example data.
  """

  import Ecto.Query

  alias GoodBase.Accounts.{Account, Scope}
  alias GoodBase.{Instrumentation, Repo}
  alias GoodBase.Runtime.Production.Access.Page
  alias GoodBase.Runtime.Production.{OperationDetail, Policy, Reads, Release}
  alias GoodBase.Runtime.Production.Storage.AccessEvent

  @db [log: false, telemetry_event: nil, timeout: 750]

  @type search :: %{
          caller: Page.t(),
          args: map(),
          examples: [map()],
          gaps: [String.t()],
          next: String.t() | nil,
          skipped: %{optional(String.t()) => pos_integer()} | :unavailable,
          captures?: boolean(),
          limits: map()
        }

  @doc "Whether this node records examples of an operation for any account."
  @spec status({String.t(), pos_integer()}) :: :ok | {:error, :off | :not_captured}
  def status(operation) do
    with pid when is_pid(pid) <- Process.whereis(Reads),
         {:ok, policy} <- policy() do
      captured? =
        Enum.any?(Policy.settings(policy), fn {_, settings} ->
          operation in Map.values(Policy.captures(settings))
        end)

      if captured?, do: :ok, else: {:error, :not_captured}
    else
      _ -> {:error, :off}
    end
  end

  @doc "Builds to search, the running one first. A build without a label records no examples."
  @spec builds([String.t()]) :: [String.t()]
  def builds(recorded) do
    [Instrumentation.build_id() | Enum.reverse(recorded)]
    |> Enum.uniq()
    |> Enum.filter(&OperationDetail.build?/1)
  end

  @doc """
  The first page of one account's examples in a window of closed UTC minutes.
  `filters` may hold a `"build"` and an `"outcome"`.
  """
  @spec search(Scope.t(), Account.t(), {String.t(), pos_integer()}, map(), map()) ::
          {:ok, search()} | {:error, atom()}
  def search(scope, account, {name, revision}, filters, %{from: from, to: to}) do
    args =
      Map.merge(filters, %{
        "operation" => name,
        "revision" => Integer.to_string(revision),
        "from" => DateTime.to_iso8601(from),
        "to" => DateTime.to_iso8601(to)
      })

    caller = Page.open(scope, account.id)

    with {:ok, policy} <- policy(),
         {:ok, page} <- page(caller, args) do
      {:ok, settings} = Policy.account(policy, Policy.pin(policy), account.id)

      {:ok,
       Map.merge(page, %{
         caller: caller,
         args: args,
         skipped: skipped(policy, account.id, from, to),
         captures?: {name, revision} in Map.values(Policy.captures(settings)),
         limits: Policy.limits(policy)
       })}
    end
  end

  @doc "Adds the next page. The search it continues lasts one minute."
  @spec more(search()) :: {:ok, search()} | {:error, atom()}
  def more(%{next: cursor} = search) when is_binary(cursor) do
    with {:ok, page} <- page(search.caller, Map.put(search.args, "cursor", cursor)) do
      {:ok,
       %{
         search
         | examples: search.examples ++ page.examples,
           gaps: Enum.uniq(search.gaps ++ page.gaps),
           next: page.next
       }}
    end
  end

  @doc "One stored example with its timed events."
  @spec open(Scope.t(), binary(), binary()) :: {:ok, map()} | {:error, atom()}
  def open(scope, account_id, incident_id) do
    with {:ok, envelope} <-
           read(Page.open(scope, account_id), :incident, %{"id" => incident_id}),
         do: {:ok, envelope["data"]}
  end

  defp page(caller, args) do
    with {:ok, envelope} <- read(caller, :operation_examples, args) do
      {:ok,
       %{
         examples: envelope["data"]["examples"],
         gaps: Enum.map(envelope["coverage"]["gaps"], & &1["code"]),
         next: envelope["next_cursor"]
       }}
    end
  end

  defp read(caller, operation, args) do
    with pid when is_pid(pid) <- Process.whereis(Reads),
         {:ok, policy} <- policy() do
      request = %{
        deployment: Policy.pin(policy).deployment,
        operation: operation,
        reason: :investigation,
        runtime_id: nil
      }

      with {:ok, _, envelope} <- Reads.read(pid, caller, request, args), do: {:ok, envelope}
    else
      _ -> {:error, :off}
    end
  end

  # The policy this node booted with. Reads still check the lease, pin and reader.
  defp policy do
    case Release.active() do
      {:ok, _} = ok -> ok
      :error -> {:error, :off}
    end
  end

  # Each node adds its skipped totals to the ledger about once a minute.
  defp skipped(policy, account_id, from, to) do
    from(e in AccessEvent,
      where: e.operation == :drops and e.account_id == ^account_id,
      where: e.deployment == ^Policy.pin(policy).deployment,
      where: e.at >= ^from and e.at < ^DateTime.add(to, 60),
      group_by: e.gap_codes,
      select: {e.gap_codes, type(sum(e.count), :integer)}
    )
    |> Repo.all(@db)
    |> Map.new(fn {[reason], count} -> {reason, count} end)
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> :unavailable
  end
end
