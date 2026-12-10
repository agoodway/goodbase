defmodule GoodBase.Issues.Otel.Setup do
  @moduledoc """
  Attaches OpenTelemetry auto-instrumentation for Phoenix, LiveView, and Ecto.

  The host application remains responsible for configuring the `:opentelemetry`
  SDK exporter in `config/runtime.exs`.
  """

  require Logger

  @doc "Attaches each enabled OpenTelemetry instrumentation library."
  @spec setup_auto_instrumentation(map()) :: :ok
  def setup_auto_instrumentation(otel_config) do
    attached =
      []
      |> maybe_attach(:phoenix, Map.get(otel_config, :phoenix, true), fn ->
        # opentelemetry_phoenix accepts :liveview at runtime, but its typespec omits it.
        # credo:disable-for-next-line Credo.Check.Refactor.Apply
        apply(OpentelemetryPhoenix, :setup, [[liveview: false]])
      end)
      |> maybe_attach(:liveview, Map.get(otel_config, :liveview, true), fn ->
        OpentelemetryLiveView.setup()
      end)
      |> maybe_attach(:ecto, ecto_prefix_enabled?(otel_config[:ecto_repo_prefix]), fn ->
        OpentelemetryEcto.setup(otel_config[:ecto_repo_prefix])
      end)

    if attached != [] do
      Logger.info(
        "GoodBase.Issues.Otel: Auto-instrumentation attached: #{inspect(Enum.reverse(attached))}"
      )
    end

    :ok
  end

  defp ecto_prefix_enabled?(prefix) when is_list(prefix) and prefix != [], do: true
  defp ecto_prefix_enabled?(_other), do: false

  defp maybe_attach(attached, _label, false, _fun), do: attached

  defp maybe_attach(attached, label, true, fun) do
    fun.()
    [label | attached]
  rescue
    error ->
      Logger.error("GoodBase.Issues.Otel: #{label} instrumentation failed: #{inspect(error)}")
      attached
  end
end
