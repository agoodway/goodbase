defmodule GoodBase.Runtime.Production.OperationDrops do
  @moduledoc """
  Bounded in-memory history of captured events that never became incidents.
  It holds times, operations and build labels only, per tenant, and starts empty on every boot.

  Drops share an entry per operation, build and completion minute. A drop without complete
  operation detail has no build, matches every build, and covers its whole
  callback. Above 512 entries, a tenant's oldest entries merge into one span that
  also matches every operation and build. Overflow can overstate a loss but never hide one.
  """

  alias GoodBase.Features.Catalog
  alias GoodBase.Runtime.Production.Policy

  @limit 512
  @minute_us 60_000_000
  # Rules admit no longer callback, so this bounds one whose duration is unknown.
  @max_duration_us 86_400_000_000

  @typep entry :: {first :: integer(), last :: integer(), recorded :: integer()}
  @type t :: %{
          binary() => %{({Catalog.key(), binary() | nil, integer()} | :older) => entry()}
        }

  @doc "Record a lost terminal if its account captures the unit it is an event of."
  @spec record(t(), Policy.t(), map(), DateTime.t()) :: t()
  def record(history, policy, event, now \\ DateTime.utc_now()) do
    # A shed supplement leaves no :detail key, but its terminal is still the unit's event.
    with {:ok, account} <- Policy.account(policy, Policy.pin(policy), event.account_id),
         {:ok, operation} <- Map.fetch(Policy.captures(account), event.action) do
      {build, first, last} = locate(event)
      key = {operation, build, div(last, @minute_us)}
      entry = {first, last, unix(now)}
      entries = Map.get(history, event.account_id, %{})

      entries =
        if is_map_key(entries, key),
          do: entries,
          else: retained(entries, floor_us(Policy.limits(policy).retention_seconds, now))

      Map.put(history, event.account_id, entries |> put(key, entry) |> bound())
    else
      :error -> history
    end
  end

  @doc "Combine two histories. Merging the same history again changes nothing."
  @spec merge(t(), t()) :: t()
  def merge(left, right) do
    Map.merge(left, right, fn _, a, b -> a |> Map.merge(b, &join/3) |> bound() end)
  end

  @doc "Forget drops that ended before the retention floor."
  @spec prune(t(), pos_integer(), DateTime.t()) :: t()
  def prune(history, retention_seconds, now) do
    floor = floor_us(retention_seconds, now)

    for {account, entries} <- history,
        kept = retained(entries, floor),
        kept != %{},
        into: %{},
        do: {account, kept}
  end

  @doc """
  Whether a drop known by as_of could belong to this operation and half-open
  window. A nil build asks about every build.
  """
  @spec dropped?(
          t(),
          binary(),
          {Catalog.key(), binary() | nil},
          {DateTime.t(), DateTime.t()} | nil,
          DateTime.t()
        ) :: boolean()
  def dropped?(_, _, _, nil, _), do: false

  def dropped?(history, account, wanted, {from, to}, as_of) do
    {from, to} = {unix(from), unix(to)}
    known_by = unix(as_of)

    history
    |> Map.get(account, %{})
    |> Enum.any?(fn {key, {first, last, recorded}} ->
      wanted?(key, wanted) and last >= from and first < to and recorded <= known_by
    end)
  end

  defp wanted?(:older, _), do: true

  defp wanted?({operation, known, _}, {operation, build}),
    do: nil in [known, build] or known == build

  defp wanted?(_, _), do: false

  defp locate(%{detail: %{"status" => "complete", "build_id" => build, "completed_at" => at}}) do
    {:ok, completed, 0} = DateTime.from_iso8601(at)
    {build, unix(completed), unix(completed)}
  end

  defp locate(event) do
    last = unix(event.triggered_at)
    {nil, last - (event.duration_us || @max_duration_us), last}
  end

  defp put(entries, key, entry), do: Map.update(entries, key, entry, &join(key, &1, entry))

  defp join(_, {first, last, recorded}, {other_first, other_last, other_recorded}),
    do: {min(first, other_first), max(last, other_last), min(recorded, other_recorded)}

  defp bound(entries) do
    {older, recent} = Map.pop(entries, :older)
    excess = map_size(recent) - @limit

    if excess > 0 do
      {oldest, recent} =
        recent |> Enum.sort_by(fn {_, {_, last, _}} -> last end) |> Enum.split(excess)

      Enum.reduce(oldest, restore(Map.new(recent), older), fn {_, entry}, acc ->
        put(acc, :older, entry)
      end)
    else
      entries
    end
  end

  defp restore(entries, nil), do: entries
  defp restore(entries, older), do: Map.put(entries, :older, older)

  defp retained(entries, floor),
    do: Map.filter(entries, fn {_, {_, last, _}} -> last >= floor end)

  defp floor_us(retention_seconds, now), do: unix(now) - retention_seconds * 1_000_000
  defp unix(at), do: DateTime.to_unix(at, :microsecond)
end
