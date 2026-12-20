defmodule GoodBase.Durex.Store do
  @moduledoc """
  Runtime-configurable `Durex.Store` backend for Goodbase GenServers.

  Delegates `write/3`, `read/1`, and `delete/1` to the store configured under
  `config :goodbase, GoodBase.Durex, store: ...` (defaulting to
  `Durex.Store.Postgres`). When `enabled: false`, behaves as a no-op so
  checkpointing can be disabled per environment or deployment without editing
  individual GenServers.
  """

  @behaviour Durex.Store

  alias GoodBase.Durex, as: BaseDurex

  @impl Durex.Store
  @doc "Writes a checkpoint payload to the configured store, or no-ops when disabled."
  @spec write(String.t(), binary(), keyword()) :: :ok | {:error, term()}
  def write(key, payload, opts \\ []) do
    if BaseDurex.enabled?() do
      BaseDurex.store().write(key, payload, opts)
    else
      :ok
    end
  end

  @impl Durex.Store
  @doc "Reads a checkpoint payload from the configured store, or returns `{:ok, nil}` when disabled."
  @spec read(String.t()) :: {:ok, binary() | nil} | {:error, term()}
  def read(key) do
    if BaseDurex.enabled?() do
      BaseDurex.store().read(key)
    else
      {:ok, nil}
    end
  end

  @impl Durex.Store
  @doc "Deletes a checkpoint from the configured store, or no-ops when disabled."
  @spec delete(String.t()) :: :ok | {:error, term()}
  def delete(key) do
    if BaseDurex.enabled?() do
      BaseDurex.store().delete(key)
    else
      :ok
    end
  end
end
