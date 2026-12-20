defmodule GoodBase.Issues.IncidentLinkFixture do
  @moduledoc "Local writer and occurrence assertions for optional attachment integration tests."
  import Ecto.Query
  alias GoodBase.Issues.{IncidentSink, LocalWriter, Occurrence, TelemetryCapture}
  alias GoodBase.Repo

  @doc "Capture a LiveView failure synchronously for cross-application tests."
  @spec exception(map()) :: :ok
  def exception(metadata) do
    ExUnit.Callbacks.start_supervised!({TelemetryCapture, attach_logger: false})

    TelemetryCapture.handle_event(
      [:phoenix, :live_view, :handle_event, :exception],
      %{},
      metadata,
      %{}
    )

    LocalWriter.flush()
  end

  @doc "Expose the real sink with test-only access to scoped occurrence IDs and deletion."
  @spec local() :: map()
  def local do
    GoodBase.TestEnv.put_env_on_exit(:goodbase_issues, :local_enabled, true)
    ExUnit.Callbacks.start_supervised!(LocalWriter)

    %{
      sink: IncidentSink,
      ids: fn account ->
        Repo.all(from(o in Occurrence, where: o.account_id == ^account, select: o.id))
      end,
      remove: fn id -> Repo.delete!(Repo.get!(Occurrence, id)) end
    }
  end
end
