defmodule GoodBase.Settings.Sources.Setup do
  @moduledoc "How often the background job reruns every setup check."
  @behaviour GoodBase.Settings.Source

  alias GoodBase.Settings.Setting

  @impl true
  def key, do: "setup"

  @impl true
  def name, do: "Setup"

  @impl true
  def description, do: "Background rechecks of the setup checklist at /admin/setup."

  @impl true
  def settings do
    [
      %Setting{
        key: "setup:recheck_interval_minutes",
        label: "Setup recheck interval (minutes)",
        description:
          "How often a background job reruns every setup check so the admin banner notices drift. Set to 0 to turn the background check off.",
        type: :integer,
        default: 15,
        config: [:goodbase, GoodBase.Setup, :recheck_interval_minutes],
        env: "GOODBASE_SETUP_RECHECK_MINUTES",
        min: 0,
        max: 1440
      }
    ]
  end
end
