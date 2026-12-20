defmodule GoodBase.CDC do
  @moduledoc "Runtime configuration for a single source generation."
  @doc "Returns the active generation and merged destinations."
  def config do
    opts = Application.get_env(:goodbase_cdc, __MODULE__, enabled: false)

    destinations =
      Keyword.get(opts, :destinations, []) ++
        Application.get_env(:goodbase_cdc, :extra_destinations, [])

    Keyword.put(opts, :destinations, destinations)
  end

  @doc "Executes an internal parameterized statement with parameter logging disabled."
  def query(sql, params \\ []),
    do: GoodBase.Repo.query!(sql, params, log: false, telemetry_event: nil)

  @doc "Hashes a stable representation of configuration or identity."
  def digest(term), do: :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))

  @doc "Emits a bounded CDC telemetry event."
  def signal(event, values, labels \\ %{}),
    do: :telemetry.execute([:goodbase, :cdc, event], values, labels)
end

defmodule GoodBase.CDC.Destination do
  @moduledoc "Local durable acceptance in the dispatcher's Repo transaction. No network calls."
  @callback validate!(map(), map()) :: :ok
  @callback deliver(map(), map()) ::
              :ok | {:ok, String.t()} | {:error, term()} | {:reject, atom()}
  @callback recovery() :: :manual | :snapshot | :archive
  @callback transfer_invalidation?() :: boolean()
  @optional_callbacks transfer_invalidation?: 0
end
