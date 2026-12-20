defmodule GoodBase.DebugLog.Handler do
  @moduledoc """
  Behaviour for a module that turns telemetry events into debug log entries.

  Write a handler when an event deserves a deliberate shape. For quick
  visibility, `GoodBase.DebugLog.register(capture: [...])` needs no module.

      defmodule MyApp.DebugLog.StripeHandler do
        @behaviour GoodBase.DebugLog.Handler

        @impl true
        def events, do: [[:my_app, :stripe, :request, :stop]]

        @impl true
        def project(_event, measurements, metadata) do
          {:ok,
           %{
             account_id: metadata.account_id,
             data: %{status: metadata.status, duration: measurements.duration}
           }}
        end
      end

  Register it from the app's `Application.start/2` with
  `GoodBase.DebugLog.register(handlers: [MyApp.DebugLog.StripeHandler])`.

  `project/3` runs in the process that emitted the event, so it must be
  quick and must not touch the database or the network. If it raises, the
  entry is dropped and the emitter is unaffected.
  """

  @typedoc """
  What `project/3` returns for an event worth storing.

  `:data` is required and must be a map. The other keys default to a
  generated UUID, `:info`, `nil`, the process's Logger `request_id`, and now.
  """
  @type projection :: %{
          required(:data) => map(),
          optional(:id) => Ecto.UUID.t(),
          optional(:level) => :debug | :info | :warning | :error,
          optional(:account_id) => Ecto.UUID.t() | nil,
          optional(:correlation_id) => String.t() | nil,
          optional(:occurred_at) => DateTime.t()
        }

  @doc "The telemetry events this handler subscribes to."
  @callback events() :: [:telemetry.event_name()]

  @doc """
  Projects one event into an entry.

  Return `:ignore` to store nothing, or `{:error, code}` with a fixed atom to
  count the event as dropped for that reason.
  """
  @callback project(
              event :: :telemetry.event_name(),
              measurements :: map(),
              metadata :: map()
            ) :: {:ok, projection()} | :ignore | {:error, atom()}
end
