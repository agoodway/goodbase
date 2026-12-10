defmodule GoodBase.PgRest.Resource.PostCompile do
  @moduledoc """
  Post-compile hook that narrows `__pgrest_effective__/0` on account-scoped
  resources whose `:writable` option defaulted to `:all`, excluding the account
  foreign-key field from client-writable columns.
  """

  @doc "Overrides `__pgrest_effective__/0` to drop the account field from `:writable` when `:all`."
  defmacro __before_compile__(env) do
    account_scoped? = Module.get_attribute(env.module, :goodbase_pgrest_account_scoped)
    writable_opt = Module.get_attribute(env.module, :goodbase_pgrest_writable)
    account_field = Module.get_attribute(env.module, :goodbase_pgrest_account_field)

    if account_scoped? and writable_opt == :all do
      quote do
        defoverridable __pgrest_effective__: 0

        @doc false
        @spec __pgrest_effective__() :: map()
        def __pgrest_effective__ do
          excluded = [unquote(account_field) | __MODULE__.__schema__(:redact_fields)]
          writable = __MODULE__.__schema__(:fields) -- excluded

          PgRest.Resource.effective_columns(__MODULE__, @pgrest_readable, writable)
        end
      end
    end
  end
end
