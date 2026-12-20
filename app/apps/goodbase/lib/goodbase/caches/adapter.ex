defmodule GoodBase.Caches.Adapter do
  @moduledoc """
  Local inspection contract for a cache with `kind: :custom`. Return at most
  the requested number of keys. The console handles authorization, redaction,
  filtering, paging and auditing. Enable mutation flags only when implemented.
  """
  @callback info() :: %{
              running?: boolean(),
              entry_count: non_neg_integer(),
              memory_bytes: non_neg_integer() | nil
            }
  @callback keys(pos_integer()) :: [term()]
  @callback fetch(term()) :: {:ok, term()} | :error
  @callback delete(term()) :: :ok | {:error, term()}
  @callback clear_namespace(String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  @callback flush() :: {:ok, non_neg_integer()} | {:error, term()}
  @callback reload() :: :ok | {:error, term()}
  @optional_callbacks delete: 1, clear_namespace: 1, flush: 0, reload: 0

  @doc "Checks the adapter can provide all operations enabled for a cache."
  @spec validate!(GoodBase.Caches.Spec.t()) :: :ok
  def validate!(%{kind: :custom, module: mod} = spec) do
    required =
      [info: 0, keys: 1, fetch: 1] ++
        if(spec.clearable?, do: [delete: 1, clear_namespace: 1, flush: 0], else: []) ++
        if(spec.reloadable?, do: [reload: 0], else: [])

    unless Code.ensure_loaded?(mod) and
             Enum.all?(required, fn {f, a} -> function_exported?(mod, f, a) end) do
      raise ArgumentError, "invalid cache adapter #{inspect(mod)} for #{spec.id}"
    end

    :ok
  end

  def validate!(_), do: :ok
end
