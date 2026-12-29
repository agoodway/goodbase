defmodule GoodBase.Repo do
  @moduledoc """
  The PostgreSQL repository shared by every app in the umbrella.
  """
  use Ecto.Repo,
    otp_app: :goodbase,
    adapter: Ecto.Adapters.Postgres

  alias GoodBase.Repo.RedactedLog

  # Runs after the adapter's own hook, which defines the raw SQL functions.
  @before_compile GoodBase.Repo.RawSQL

  # Ecto logs a write's values before encrypting them; see GoodBase.Repo.RedactedLog.
  # Ecto.Multi and the 1-arity forms call these.
  defoverridable insert: 2,
                 insert!: 2,
                 update: 2,
                 update!: 2,
                 insert_or_update: 2,
                 insert_or_update!: 2

  @impl true
  def insert(struct, opts), do: super(struct, RedactedLog.opts(__MODULE__, struct, opts))
  @impl true
  def insert!(struct, opts), do: super(struct, RedactedLog.opts(__MODULE__, struct, opts))
  @impl true
  def update(changeset, opts), do: super(changeset, RedactedLog.opts(__MODULE__, changeset, opts))
  @impl true
  def update!(changeset, opts),
    do: super(changeset, RedactedLog.opts(__MODULE__, changeset, opts))

  @impl true
  def insert_or_update(changeset, opts),
    do: super(changeset, RedactedLog.opts(__MODULE__, changeset, opts))

  @impl true
  def insert_or_update!(changeset, opts),
    do: super(changeset, RedactedLog.opts(__MODULE__, changeset, opts))

  # Every read, update_all and delete_all, including Boruta's, passes through here.
  @impl true
  def prepare_query(_operation, query, opts),
    do: {query, RedactedLog.query_opts(__MODULE__, query, opts)}

  # Ecto routes both transaction/2 and transact/2 (including Multi) through
  # this function. Only the outer call owns the process-local callback list.
  @callbacks_key {__MODULE__, :after_commit}
  defoverridable transact: 2
  @impl true
  def transact(fun_or_multi, opts) do
    if Process.get(@callbacks_key) do
      super(fun_or_multi, opts)
    else
      Process.put(@callbacks_key, [])

      try do
        result = super(fun_or_multi, opts)
        callbacks = Process.delete(@callbacks_key)
        if match?({:ok, _}, result), do: callbacks |> Enum.reverse() |> Enum.each(& &1.())
        result
      after
        Process.delete(@callbacks_key)
      end
    end
  end

  @doc "True inside a transaction managed by this repository’s outer callback frame."
  @spec managed_transaction?() :: boolean()
  def managed_transaction?, do: is_list(Process.get(@callbacks_key)) and in_transaction?()

  @doc "Runs after the outermost successful Repo transaction, or immediately outside a transaction."
  @spec after_commit((-> term())) :: :ok
  def after_commit(fun) when is_function(fun, 0) do
    case Process.get(@callbacks_key) do
      nil -> fun.()
      callbacks -> Process.put(@callbacks_key, [fun | callbacks])
    end

    :ok
  end
end
