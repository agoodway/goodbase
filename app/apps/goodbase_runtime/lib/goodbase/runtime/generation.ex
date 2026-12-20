defmodule GoodBase.Runtime.Generation do
  @moduledoc """
  Supervises one local generation. Losing a permanent child replaces all
  siblings together. The third failure in 60 seconds shuts down this tree
  until application restart, leaving the application root running.

  Child start callbacks must return sanitized errors. OTP can report child
  failures independently of the startup warning.
  """

  use Supervisor, restart: :temporary

  require Logger

  @slots [:identity, :process_refs, :workers, :observation, :tracing, :history, :listener]

  @doc "Starts an unnamed generation from trusted child specs grouped by slot."
  @spec start_link(keyword()) :: Supervisor.on_start() | :ignore
  def start_link(slots) do
    case Supervisor.start_link(__MODULE__, slots) do
      {:error, _reason} ->
        Logger.warning("GoodBase Runtime disabled after generation startup failed")
        :ignore

      result ->
        result
    end
  end

  @impl true
  def init(slots) do
    slots = Keyword.validate!(slots, @slots)
    children = Enum.flat_map(@slots, &Keyword.get(slots, &1, []))
    Supervisor.init(children, strategy: :one_for_all, max_restarts: 2, max_seconds: 60)
  end
end
