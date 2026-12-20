defmodule GoodBase.Runtime do
  @moduledoc """
  Bounded local Runtime reads. Both adapters require an already supervised
  development generation. Neither starts a generation or accepts a policy.
  """

  alias GoodBase.Runtime.Dispatch

  @type result :: {:ok, map()} | {:error, map()}

  @doc """
  Inspect the current generation using a string verb and string-keyed params.
  Options are :runtime_id to pin an instance, :version (1) and :budget_ms (1..1000).
  """
  @spec request(term(), term(), term()) :: result()
  def request(operation, params, options \\ []) do
    Dispatch.request(Dispatch, operation, params, options)
  end

  @doc "Dispatch a decoded request, including hello, from the local listener."
  @spec dispatch_local(term()) :: result()
  def dispatch_local(request), do: Dispatch.dispatch_local(Dispatch, request)
end
