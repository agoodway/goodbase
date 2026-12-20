defmodule GoodBase.PluginConfigurationFixtures do
  @moduledoc false

  def installed do
    %{
      settings_version: 1,
      fields: %{
        "name" => %{type: :string, min: 2, max: 8, required: true},
        "count" => %{type: :integer, min: 1, max: 10, default: 3, required: true},
        "active" => %{type: :boolean, default: false, required: true}
      },
      secret_slots: %{"token" => true}
    }
  end

  def invalid_settings,
    do: [
      {%{}, ["settings", "name"], :required},
      {%{"unknown" => true}, ["settings"], :unknown},
      {%{"name" => "x"}, ["settings", "name"], :range},
      {%{"name" => "ok", "count" => 11}, ["settings", "count"], :range}
    ]
end
