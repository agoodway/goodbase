defmodule GoodBase.Repo.RawSQL do
  @moduledoc """
  Makes raw SQL honour the repo's `stacktrace: true` option.

  Ecto adds the caller's stack to a query's telemetry in `Repo.all/2`,
  `Repo.update/2` and its other functions, but `Repo.query/3` goes straight to
  the adapter and skips that step. Without the stack, the query log and Runtime
  can't say which line ran the SQL.
  """

  @doc "Overrides the adapter's `query/3` and `query!/3`, keeping their arguments and results."
  defmacro __before_compile__(_env) do
    quote do
      defoverridable query: 3, query!: 3

      def query(sql, params, opts), do: super(sql, params, put_stacktrace(opts))
      def query!(sql, params, opts), do: super(sql, params, put_stacktrace(opts))

      defp put_stacktrace(opts) do
        if opts[:stacktrace] || Ecto.Adapter.lookup_meta(get_dynamic_repo())[:stacktrace] do
          {:current_stacktrace, stacktrace} = Process.info(self(), :current_stacktrace)
          Keyword.put(opts, :stacktrace, stacktrace)
        else
          opts
        end
      end
    end
  end
end
