defmodule GoodBase.PgRest.Function do
  @moduledoc """
  Thin Goodbase wrapper over `PgRest.Function` that declares the API key scope
  and member permission required to execute an RPC function.

      defmodule MyApp.API.Functions.ArchiveTasks do
        use GoodBase.PgRest.Function,
          schema: "public",
          name: "archive_tasks",
          params: [{"before_date", "date"}],
          returns: {:scalar, "integer"},
          volatility: :volatile,
          scope: :write,
          permission: "tasks:manage"
      end

  `:scope` (`:read` or `:write`) and `:permission` (a permission name in
  `GoodBase.Authorization.Catalog` or `nil`) are required and validated at
  compile time with `GoodBase.Authorization.Rule.validate!/2`. All remaining
  options are forwarded verbatim to `PgRest.Function`.
  """

  alias GoodBase.Authorization.Rule

  @rule_keys [:scope, :permission]

  @doc false
  defmacro __using__(opts) do
    opts = Macro.expand_literals(opts, __CALLER__)
    rule_opts = Keyword.take(opts, @rule_keys)
    {scope, permission} = Rule.validate!("GoodBase.PgRest.Function", rule_opts)
    rule = Rule.new("api", scope, permission)
    pgrest_opts = Keyword.drop(opts, @rule_keys)

    quote do
      use PgRest.Function, unquote(pgrest_opts)

      @doc false
      @spec __goodbase_pgrest_rule__() :: Rule.t()
      def __goodbase_pgrest_rule__, do: unquote(Macro.escape(rule))
    end
  end
end
