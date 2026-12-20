defmodule GoodBase.Runtime.Observation.Views.Ingress do
  @moduledoc false

  alias GoodBase.Runtime.Observation.Schema
  alias GoodBase.Runtime.Observation.Views.TabTag
  alias Phoenix.LiveView

  @slots 256

  @doc "Creates a private tab secret and shared staging slots using the supplied labels and clock."
  def new(labels, now) do
    %{
      secret: :crypto.strong_rand_bytes(32),
      slots: :ets.new(__MODULE__, [:public, :set]),
      counters: :atomics.new(2, []),
      labels: labels,
      now: now
    }
  end

  @doc "Returns the tab digest on the first connected root mount or `nil` for an ineligible mount."
  def start(%LiveView.Socket{parent_pid: nil} = socket, secret) do
    with true <- LiveView.connected?(socket),
         params when is_map(params) <- LiveView.get_connect_params(socket),
         0 <- Map.get(params, "_mounts", 0),
         {:ok, digest} <- TabTag.from_connect_params(params, secret) do
      digest
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  def start(_, _), do: nil

  @doc """
  Queues an approved view binding for a local process after mount succeeds.
  Returns `:error` if the binding is invalid or all eight slot probes fail.
  """
  def stage(ingress, <<_::256>> = digest, id, view, pid)
      when is_pid(pid) and node(pid) == node() and is_binary(view) and byte_size(view) in 1..96 do
    if Schema.id?(id, "lv_") and approved?(ingress.labels, view) do
      ticket = :atomics.add_get(ingress.counters, 1, 1)

      row =
        {ticket, ingress.now.(), :binary.copy(digest), :binary.copy(id), :binary.copy(view), pid}

      case insert(ingress.slots, ticket, row) do
        :ok -> :ok
        :error -> reject(ingress)
      end
    else
      :error
    end
  rescue
    ArgumentError -> :error
  end

  def stage(_, _, _, _, _), do: :error

  @doc "Counts a rejected binding and returns `:error`."
  def reject(ingress) do
    :atomics.add(ingress.counters, 2, 1)
    :error
  end

  defp insert(slots, ticket, row) do
    Enum.reduce_while(0..7, :error, fn offset, _ ->
      if :ets.insert_new(slots, {rem(ticket + offset, @slots), row}),
        do: {:halt, :ok},
        else: {:cont, :error}
    end)
  end

  @doc "Removes queued bindings and returns them in ticket order for the single consumer."
  def drain(ingress) do
    ingress.slots
    |> :ets.tab2list()
    |> Enum.map(fn {slot, row} ->
      :ets.delete(ingress.slots, slot)
      row
    end)
    |> Enum.sort()
  end

  @doc "Checks whether the view has an explicit label other than `other`."
  def approved?(labels, view) do
    view != "other" and MapSet.member?(Map.get(labels, {"lv.event", "view"}, MapSet.new()), view)
  end

  @doc "Checks that both the view and its event have explicit labels other than `other`."
  def approved?(labels, view, event) do
    approved?(labels, view) and event != "other" and
      MapSet.member?(Map.get(labels, {"lv.event", "event", view}, MapSet.new()), event)
  end
end
