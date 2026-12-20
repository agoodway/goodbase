defmodule GoodBase.Runtime.History.Projection do
  @moduledoc """
  Closed scalar projections. Free text can still contain unrecognizable secrets,
  so capture requires explicit opt-in and must stay local to the development VM.
  """
  alias GoodBase.Runtime.Observation.Repo.Statement

  @private_origins ~w(Elixir.Ecto. Elixir.DBConnection Elixir.Postgrex Elixir.Swoosh.
    Elixir.Phoenix.Logger Elixir.Plug.Logger Elixir.Mint.
    Elixir.Finch Elixir.Req. Elixir.Bamboo.)
  @sensitive ~r/authorization|bearer|cookie|password|passwd|secret|token|api[_ -]?key|private.key|session[_ -]?id|[=@]|https?:|\b(?:select|insert|delete|update)\b|(?:^|\s)\/|[a-z0-9_-]{32,128}\.[a-z0-9_-]+/i
  @levels ~w(debug info notice warning error critical alert emergency)a
  @typep projection :: {:ok, map()} | :drop

  @doc "Accepts bounded single-line Logger strings, never reports or format arguments."
  @spec logger(map()) :: projection()
  def logger(%{
        msg: {:string, line},
        level: level,
        meta: %{domain: [:elixir | _], mfa: {module, _, _}} = meta
      })
      when level in @levels and is_binary(line) and byte_size(line) in 1..16_384 and
             is_atom(module) do
    with false <- String.starts_with?(Atom.to_string(module), @private_origins),
         true <- String.valid?(line),
         false <- Regex.match?(~r/[\x00-\x1f\x7f]/, line) do
      text = if Regex.match?(@sensitive, line), do: "[REDACTED]", else: line
      msg = truncate(text)
      row = record("logger", "logger.message", meta, %{})

      projected = %{
        row
        | "message" => msg,
          "level" => Atom.to_string(level),
          "truncated" => byte_size(msg) < byte_size(text)
      }

      if byte_size(Jason.encode!(projected)) <= 4064, do: {:ok, projected}, else: :drop
    else
      _ -> :drop
    end
  end

  def logger(_), do: :drop

  defp truncate(text) when byte_size(text) <= 2048, do: :binary.copy(text)

  defp truncate(text) do
    prefix = binary_part(text, 0, 2048)

    case :unicode.characters_to_binary(prefix) do
      {:incomplete, valid, _} -> :binary.copy(valid)
      valid -> :binary.copy(valid)
    end
  end

  @doc "Converts terminal timings to microseconds and selects approved labels."
  @spec telemetry(binary(), map(), map()) :: projection()
  def telemetry(name, measurements, meta) do
    fields = labels(name, meta)

    duration =
      if name == "goodbase.repo.query",
        do: measurements[:total_time],
        else: measurements[:duration]

    fields =
      if duration in 0..9_223_372_036_854_775_807 and name != "goodbase.jobs.enqueue",
        do:
          Map.put(
            fields,
            "duration_us",
            System.convert_time_unit(duration, :native, :microsecond)
          ),
        else: fields

    {:ok, record("telemetry", name, meta, fields)}
  end

  defp labels("goodbase.repo.query", meta),
    do: %{"operation" => Statement.operation(meta[:query])}

  defp labels("phoenix.router_dispatch.stop", %{conn: %{status: status}}) when status in 100..599,
    do: %{"status" => status}

  defp labels(name, %{label: :notification_deliver})
       when name in ~w(goodbase.jobs.perform.stop goodbase.jobs.enqueue),
       do: %{"job" => "DeliverJob"}

  defp labels(_, _), do: %{}

  defp record(source, event, meta, fields) do
    %{
      "source" => source,
      "event" => event,
      "at" => DateTime.to_iso8601(DateTime.utc_now()),
      "correlation_id" =>
        correlation(meta[:correlation_id] || meta[:request_id] || Logger.metadata()[:request_id]),
      "fields" => fields,
      "message" => nil,
      "level" => nil,
      "truncated" => false
    }
  end

  @doc "Copies a bounded opaque correlation ID, omitting unsafe values."
  @spec correlation(term()) :: binary() | nil
  def correlation(value) when is_binary(value) and byte_size(value) in 1..128 do
    if Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, value) and not Regex.match?(@sensitive, value),
      do: :binary.copy(value)
  end

  def correlation(_), do: nil
end
