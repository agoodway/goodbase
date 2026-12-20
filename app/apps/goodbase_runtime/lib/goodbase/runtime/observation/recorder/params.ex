defmodule GoodBase.Runtime.Observation.Recorder.Params do
  @moduledoc "Closed CLI and in-VM request vocabulary."

  alias GoodBase.Runtime.Observation.Cuts.Reconcile
  alias GoodBase.Runtime.Observation.Schema
  alias GoodBase.Runtime.Observation.Views.TabTag

  @page ~w(limit root kind snapshot cursor)

  @doc "Checks allowed fields and bounds, applying defaults for session timing and page size."
  @spec normalize(term(), term()) :: {:ok, map()} | {:error, atom()}
  def normalize("observe.status", p) when map_size(p) == 0, do: {:ok, p}

  def normalize(op, %{"observation_id" => id} = p)
      when op in ~w(observe.get observe.stop) and map_size(p) == 1 do
    if id?(id), do: {:ok, p}, else: {:error, :invalid_request}
  end

  def normalize("observe.start", p) when map_size(p) <= 6 do
    p = Map.merge(%{"ttl_ms" => 120_000, "grace_ms" => 500}, p)

    cond do
      not only?(p, ~w(window tab view event ttl_ms grace_ms key)) -> {:error, :invalid_request}
      p["ttl_ms"] not in 1000..300_000 or p["grace_ms"] not in 0..5000 -> {:error, :invalid_limit}
      not optional?(p, "key", &key?/1) -> {:error, :invalid_request}
      not selector?(Map.take(p, ~w(window tab view event))) -> {:error, :unsupported_selector}
      true -> {:ok, p}
    end
  end

  def normalize("observe.events", %{"observation_id" => id} = p) when map_size(p) <= 6 do
    if id?(id), do: page(p, "observation_id"), else: {:error, :invalid_request}
  end

  def normalize("observe.recent", %{"since_ms" => since} = p) when map_size(p) <= 6 do
    if since in 1..300_000, do: page(p, "since_ms"), else: {:error, :invalid_limit}
  end

  def normalize(_, _), do: {:error, :invalid_request}

  defp only?(p, keys), do: Enum.all?(Map.keys(p), &(&1 in keys))
  defp optional?(p, key, check), do: not Map.has_key?(p, key) or check.(p[key])

  defp key?(k),
    do: is_binary(k) and byte_size(k) in 1..64 and Regex.match?(~r/\A[A-Za-z0-9_.-]+\z/, k)

  @doc "Checks the syntax of the epoch and session parts of an observation ID."
  @spec id?(term()) :: boolean()
  def id?(<<"obs_", epoch::binary-size(32), "_", id::binary-size(32)>>),
    do: Schema.id?("ep_" <> epoch, "ep_") and Schema.id?(id, "")

  def id?(_), do: false

  defp selector?(%{"window" => true} = p), do: map_size(p) == 1

  defp selector?(%{"tab" => tag, "view" => view, "event" => event} = p) when map_size(p) == 3 do
    match?({:ok, _}, TabTag.digest(tag, <<0::128>>)) and label?(view) and label?(event)
  end

  defp selector?(_), do: false
  defp label?(v), do: is_binary(v) and byte_size(v) in 1..96 and String.valid?(v) and v != "other"

  defp page(p, field) do
    p = Map.put_new(p, "limit", 50)

    cond do
      not only?(p, [field | @page]) -> {:error, :invalid_request}
      p["limit"] not in 1..200 -> {:error, :invalid_limit}
      not optional?(p, "root", &Schema.id?(&1, "root_")) -> {:error, :unsupported_selector}
      not optional?(p, "kind", &Reconcile.kind?/1) -> {:error, :unsupported_selector}
      not traversal?(p) -> {:error, :invalid_cursor}
      true -> {:ok, p}
    end
  end

  defp traversal?(%{"cursor" => _, "snapshot" => _}), do: false

  defp traversal?(p),
    do: optional?(p, "cursor", &token?/1) and optional?(p, "snapshot", &token?/1)

  @doc "Checks the URL-safe alphabet and 2,048-byte limit. The page reader authenticates the token."
  @spec token?(term()) :: boolean()
  def token?(v),
    do: is_binary(v) and byte_size(v) in 1..2048 and Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, v)

  @doc "Converts normalized page parameters into filters and a first, replay or continuation request."
  @spec query(map()) :: map()
  def query(p) do
    traversal =
      cond do
        p["cursor"] -> {:cursor, p["cursor"]}
        p["snapshot"] -> {:snapshot, p["snapshot"]}
        true -> :first
      end

    %{kind: p["kind"], root_id: p["root"], limit: p["limit"], traversal: traversal}
  end
end
