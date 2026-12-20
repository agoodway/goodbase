defmodule GoodBase.DataMigration do
  @moduledoc """
  Defines a versioned release migration. Keep one migration per source file.
  Declare helper files relative to it with `helpers: ["helper.ex"]`.
  Database batches run in the checkpoint transaction. Read in a stable unique
  order and advance a JSON cursor on every continuation. Reconcilers own their
  transactions and must tolerate repetition. External deliveries must support
  `delivery: :lookup` or `:idempotent` using the same durable effect ID.

  Register trusted modules by owner in `:extra_data_migrations`. Supply desired
  state separately at discovery time for `:on_change` migrations.
  """
  alias GoodBase.DataMigration.Definition

  @type cursor ::
          nil
          | boolean()
          | number()
          | String.t()
          | [cursor()]
          | %{optional(String.t()) => cursor()}
  @type code :: atom() | String.t()
  @type effect ::
          {:confirmed, cursor(), non_neg_integer()}
          | :not_sent
          | {:retry, code()}
          | {:park, code()}
  @callback run_batch(map(), cursor(), pos_integer()) ::
              {:continue, cursor(), non_neg_integer()}
              | {:done, non_neg_integer()}
              | {:retry, code()}
              | {:error, code()}
  @callback prepare_effect(map(), cursor()) :: {:ready, String.t()} | :done
  @callback send_effect(map(), String.t()) :: effect()
  @callback lookup_effect(map(), String.t()) :: effect()
  @doc "Derive a local cursor from a reviewed confirmed effect, without contacting the provider."
  @callback confirmed_checkpoint(GoodBase.DataMigration.Run.t(), String.t()) ::
              {:continue, cursor(), non_neg_integer()}
  @optional_callbacks confirmed_checkpoint: 2,
                      run_batch: 3,
                      prepare_effect: 2,
                      send_effect: 2,
                      lookup_effect: 2

  defmacro __using__(opts) do
    quote bind_quoted: [opts: opts] do
      @behaviour GoodBase.DataMigration
      for helper <- Keyword.get(opts, :helpers, []) do
        @external_resource Path.expand(helper, __DIR__)
      end

      @migration_definition Definition.build!(__MODULE__, __ENV__.file, opts)
      @doc false
      def __data_migration__, do: @migration_definition
    end
  end
end
