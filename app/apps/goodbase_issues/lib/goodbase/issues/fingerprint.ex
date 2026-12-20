defmodule GoodBase.Issues.Fingerprint do
  @moduledoc """
  Computes 64-character lowercase SHA-256 fingerprints for error deduplication.

  The same fingerprint is stored locally in `issues_errors` and sent to
  GoodIssues Cloud, so grouped errors correspond 1:1 across both.
  """

  @doc "Computes a deterministic 64-character SHA-256 fingerprint for a server error."
  @spec server(String.t(), String.t(), String.t()) :: String.t()
  def server(kind, source_function, source_line) do
    sha256(["server", kind, source_function, source_line])
  end

  @doc "Computes a deterministic 64-character SHA-256 fingerprint for a browser error."
  @spec browser(String.t(), String.t(), String.t(), String.t()) :: String.t()
  def browser(kind, source_line, top_frame, normalized_message) do
    sha256(["browser", kind, source_line, top_frame, normalized_message])
  end

  @framework_apps ~w(
    arbor_mcp
    bandit
    bcrypt_elixir
    boruta
    can_opener
    cloak
    cowboy
    db_connection
    ecto
    ecto_sql
    elixir
    finch
    gettext
    goodissues_ex
    hammer
    horde
    iptrie
    jason
    kernel
    live_filter
    logger
    mint
    nebulex
    opentelemetry
    opentelemetry_api
    opentelemetry_ecto
    opentelemetry_liveview
    opentelemetry_phoenix
    pgflow
    phoenix
    phoenix_ecto
    phoenix_html
    phoenix_live_view
    phoenix_pubsub
    plug
    plug_cowboy
    postgrex
    req
    stdlib
    swoosh
    telemetry
    telemetry_metrics
    telemetry_poller
    thousand_island
  )

  @doc "Derives `{source_function, source_line}` from normalized stacktrace frames."
  @spec source_location([map()]) :: {String.t(), String.t()}
  def source_location([]), do: {"-", "-"}

  def source_location(frames) when is_list(frames) do
    frame = Enum.find(frames, &in_app_frame?/1) || List.first(frames)
    {format_function(frame), format_line(frame)}
  end

  @doc """
  Returns whether a normalized stacktrace frame belongs to application code
  rather than framework/OTP or Hex library dependencies.

  When `config :goodbase_issues, in_app_applications: [...]` is configured,
  only frames from those OTP applications are treated as in-app. Otherwise,
  frames outside the built-in framework/library denylist are treated as in-app.
  """
  @spec in_app_frame?(term()) :: boolean()
  def in_app_frame?(%{application: app}) when is_binary(app) and app != "",
    do: in_app_application?(app)

  def in_app_frame?(%{"application" => app}) when is_binary(app) and app != "",
    do: in_app_application?(app)

  def in_app_frame?(_frame), do: false

  defp in_app_application?(app) do
    case Application.get_env(:goodbase_issues, :in_app_applications) do
      list when is_list(list) and list != [] ->
        Enum.any?(list, &(to_string(&1) == app))

      _default ->
        app not in @framework_apps
    end
  end

  defp format_function(%{module: mod, function: fun, arity: arity})
       when is_binary(mod) and is_binary(fun) and is_integer(arity) do
    "#{mod}.#{fun}/#{arity}"
  end

  defp format_function(%{module: mod, function: fun}) when is_binary(mod) and is_binary(fun),
    do: "#{mod}.#{fun}"

  defp format_function(%{function: fun}) when is_binary(fun) and fun != "", do: fun
  defp format_function(_frame), do: "-"

  defp format_line(%{file: file, line: line}) when is_binary(file) and is_integer(line),
    do: "#{file}:#{line}"

  defp format_line(%{file: file}) when is_binary(file) and file != "", do: file
  defp format_line(_frame), do: "-"

  defp sha256(parts) do
    parts
    |> Enum.map_join("|", &to_string/1)
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end
end
