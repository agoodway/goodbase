defmodule GoodBase.SearchExample.Gate do
  @moduledoc false

  @doc "Pauses searches at the specified points and notifies the calling test."
  def arm(points), do: Application.put_env(:goodbase_search, __MODULE__, {self(), points})

  @doc "Lets future searches pass without releasing any already paused."
  def disarm, do: Application.delete_env(:goodbase_search, __MODULE__)

  @doc "Releases a held search: `:go` continues, `:fail` raises inside it."
  def release(pid, action), do: send(pid, {__MODULE__, action})

  @doc "Waits for the test to release this process if the point is armed."
  def hold(point) do
    case Application.get_env(:goodbase_search, __MODULE__) do
      {owner, points} ->
        if point in points do
          send(owner, {__MODULE__, point, self()})

          receive do
            {__MODULE__, :go} -> :ok
            {__MODULE__, :fail} -> raise "held search failed"
          end
        end

      nil ->
        :ok
    end
  end
end
