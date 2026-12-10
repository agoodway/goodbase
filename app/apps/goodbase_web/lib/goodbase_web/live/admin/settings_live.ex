defmodule GoodBaseWeb.Admin.SettingsLive do
  @moduledoc """
  The installation's settings (`GoodBase.Settings`), one panel per source.

  Each panel saves on its own. A value equal to the setting's configured value
  or default stores no override, and deletes one that exists. A setting the
  environment sets is shown read-only, naming its variable.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Settings
  alias GoodBase.Settings.{Catalog, Setting}

  @impl true
  def mount(_params, _session, socket) do
    {:ok, socket |> assign(page_title: "Settings") |> load()}
  end

  # `failed` maps a source key to the params and errors of its refused save,
  # so that panel keeps what was typed.
  defp load(socket, failed \\ %{}) do
    sources =
      for {source, settings} <- Catalog.grouped() do
        {submitted, errors} = Map.get(failed, source.key(), {%{}, []})

        params =
          Map.new(settings, fn s ->
            {name(s), Map.get_lazy(submitted, name(s), fn -> to_string(Settings.value(s)) end)}
          end)

        %{
          key: source.key(),
          name: source.name(),
          settings: settings,
          origins: Map.new(settings, &{&1.key, Settings.origin(&1)}),
          form: to_form(params, as: source.key(), errors: errors)
        }
      end

    assign(socket, :sources, sources)
  end

  defp name(%Setting{key: key}), do: key |> String.split(":", parts: 2) |> List.last()

  @impl true
  def handle_event("save", %{"source" => source_key} = params, socket) do
    case Enum.find(socket.assigns.sources, &(&1.key == source_key)) do
      nil -> {:noreply, socket}
      source -> save(socket, source, Map.get(params, source_key, %{}))
    end
  end

  def handle_event("reset", %{"key" => key}, socket) do
    case Settings.reset(key, socket.assigns.current_scope) do
      :ok -> {:noreply, socket |> load() |> put_flash(:info, "Reset.")}
      {:error, :locked} -> {:noreply, put_flash(socket, :error, "The environment sets this one.")}
      {:error, :not_found} -> {:noreply, socket}
    end
  end

  # Forged or malformed events end here.
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp save(socket, source, submitted) when is_map(submitted) do
    editable = Enum.reject(source.settings, &Settings.locked?/1)

    cast =
      for setting <- editable, Map.has_key?(submitted, name(setting)) do
        {setting, Setting.cast(setting, submitted[name(setting)])}
      end

    case for({s, {:error, message}} <- cast, do: {name(s), {message, []}}) do
      [] ->
        for {setting, {:ok, value}} <- cast, value != Settings.value(setting) do
          :ok = apply_value(setting, value, socket.assigns.current_scope)
        end

        {:noreply, socket |> load() |> clear_flash(:error) |> put_flash(:info, "Saved.")}

      errors ->
        kept = Map.new(submitted, fn {k, v} -> {k, if(is_binary(v), do: v, else: "")} end)

        {:noreply,
         socket
         |> load(%{source.key => {kept, errors}})
         |> put_flash(:error, "Not saved. Fix the errors under the fields.")}
    end
  end

  defp save(socket, _source, _submitted), do: {:noreply, socket}

  # A value equal to config or the default needs no override.
  defp apply_value(setting, value, scope) do
    if value == Settings.base_value(setting),
      do: Settings.reset(setting.key, scope),
      else: Settings.put(setting.key, value, scope)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin flash={@flash} current_scope={@current_scope} title="Settings" active={:settings}>
      <p class="text-sm text-muted">
        Changes apply on every node at once. A setting its environment variable sets is read-only here; unset the variable to manage it from this page.
      </p>

      <.panel :for={source <- @sources} id={"settings-#{source.key}"} title={source.name}>
        <.form
          for={source.form}
          id={"settings-form-#{source.key}"}
          phx-submit="save"
          class="space-y-4"
        >
          <input type="hidden" name="source" value={source.key} />
          <div
            :for={setting <- source.settings}
            id={"setting-#{source.key}-#{name(setting)}"}
            class="grid gap-x-4 sm:grid-cols-[minmax(0,32rem)_auto] sm:items-start"
          >
            <.setting_field
              setting={setting}
              locked={source.origins[setting.key] == :env}
              field={source.form[name(setting)]}
            />
            <div class={[
              "mb-2 flex items-center gap-2",
              setting.type != :boolean && "sm:pt-7"
            ]}>
              <.status_badge
                id={"setting-origin-#{source.key}-#{name(setting)}"}
                kind={if(source.origins[setting.key] == :override, do: "primary", else: "neutral")}
              >
                {origin_label(source.origins[setting.key])}
              </.status_badge>
              <.button
                :if={source.origins[setting.key] == :override}
                id={"setting-reset-#{source.key}-#{name(setting)}"}
                type="button"
                variant="ghost"
                size="sm"
                phx-click="reset"
                phx-value-key={setting.key}
                aria-label={"Reset #{setting.label}"}
              >
                Reset
              </.button>
            </div>
          </div>
          <.form_actions>
            <.button
              id={"save-settings-#{source.key}"}
              variant="primary"
              phx-disable-with="Saving..."
              disabled={Enum.all?(Map.values(source.origins), &(&1 == :env))}
            >
              Save {String.downcase(source.name)}
            </.button>
          </.form_actions>
        </.form>
      </.panel>
    </Layouts.admin>
    """
  end

  attr :setting, Setting, required: true
  attr :locked, :boolean, required: true
  attr :field, Phoenix.HTML.FormField, required: true

  defp setting_field(%{setting: %Setting{type: :boolean}} = assigns) do
    ~H"""
    <.switch field={@field} label={@setting.label} disabled={@locked}>
      <:description>{hint(@setting, @locked)}</:description>
    </.switch>
    """
  end

  defp setting_field(assigns) do
    ~H"""
    <.input
      field={@field}
      type={if(@setting.type == :integer, do: "number", else: "text")}
      label={@setting.label}
      hint={hint(@setting, @locked)}
      min={@setting.min}
      max={@setting.max}
      maxlength={@setting.max_length}
      autocomplete="off"
      disabled={@locked}
    />
    """
  end

  defp hint(setting, locked) do
    if locked,
      do: "#{setting.description} Set by #{setting.env}.",
      else: setting.description
  end

  defp origin_label(:override), do: "Overridden"
  defp origin_label(:env), do: "Environment"
  defp origin_label(:config), do: "Config"
  defp origin_label(:default), do: "Default"
end
