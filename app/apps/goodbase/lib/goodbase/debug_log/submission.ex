defmodule GoodBase.DebugLog.Submission do
  @moduledoc """
  Turns a telemetry event into the attributes of an entry, through a handler.

  This runs in the process that emitted the event. It calls the handler's
  `project/3`, fills in defaults, sanitises `data` and checks its size.
  Nothing here raises: a handler that raises or returns the wrong shape
  yields `{:error, :invalid}`.
  """

  alias GoodBase.DebugLog
  alias GoodBase.DebugLog.{Registry, Sanitizer, Settings}

  @levels [:debug, :info, :warning, :error]
  @max_correlation_length 255

  @type attrs :: %{
          id: Ecto.UUID.t(),
          event: String.t(),
          level: String.t(),
          account_id: Ecto.UUID.t() | nil,
          correlation_id: String.t() | nil,
          occurred_at: DateTime.t(),
          data: map()
        }

  @doc """
  Builds the attributes of an entry for `event`, as projected by `handler`.

  Returns `:ignore` or the handler's own `{:error, code}` unchanged,
  `{:error, :invalid}` when the handler raises or its projection has the
  wrong shape, and `{:error, :too_large}` when the encoded `data` exceeds
  the `:max_bytes` setting.
  """
  @spec build(module(), :telemetry.event_name(), map(), map()) ::
          {:ok, attrs()} | :ignore | {:error, atom()}
  def build(handler, event, measurements, metadata) do
    case handler.project(event, measurements, metadata) do
      {:ok, %{data: data} = projection} when is_map(data) and not is_struct(data) ->
        attrs(event, projection)

      :ignore ->
        :ignore

      {:error, code} when is_atom(code) ->
        {:error, code}

      _other ->
        {:error, :invalid}
    end
  rescue
    _error -> {:error, :invalid}
  catch
    _kind, _reason -> {:error, :invalid}
  end

  defp attrs(event, projection) do
    with {:ok, id} <- id(projection),
         {:ok, level} <- level(projection),
         {:ok, occurred_at} <- occurred_at(projection),
         {:ok, data} <- data(projection.data) do
      {:ok,
       %{
         id: id,
         event: DebugLog.event_name(event),
         level: level,
         account_id: account_id(projection[:account_id]),
         correlation_id: correlation_id(projection[:correlation_id]),
         occurred_at: occurred_at,
         data: data
       }}
    end
  end

  defp id(%{id: id}) do
    case uuid(id) do
      nil -> {:error, :invalid}
      id -> {:ok, id}
    end
  end

  defp id(_projection), do: {:ok, Ecto.UUID.generate()}

  defp level(%{level: level}) when level in @levels, do: {:ok, Atom.to_string(level)}
  defp level(%{level: _other}), do: {:error, :invalid}
  defp level(_projection), do: {:ok, "info"}

  defp occurred_at(%{occurred_at: %DateTime{time_zone: "Etc/UTC"} = at}),
    do: {:ok, with_microseconds(at)}

  defp occurred_at(%{occurred_at: _other}), do: {:error, :invalid}
  defp occurred_at(_projection), do: {:ok, DateTime.utc_now()}

  # The column is utc_datetime_usec, which only accepts full precision.
  defp with_microseconds(%DateTime{microsecond: {value, _precision}} = at),
    do: %{at | microsecond: {value, 6}}

  defp data(data) do
    data = Sanitizer.sanitize(data, Registry.redact_keys())

    if byte_size(Jason.encode!(data)) > Settings.get(:max_bytes),
      do: {:error, :too_large},
      else: {:ok, data}
  end

  defp account_id(value), do: uuid(value)

  # Only the 36-character form: Ecto.UUID.cast/1 also accepts any 16-byte
  # binary, which a short slug could be.
  defp uuid(<<_::binary-size(36)>> = value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp uuid(_other), do: nil

  defp correlation_id(nil), do: correlation_string(Logger.metadata()[:request_id])
  defp correlation_id(value), do: correlation_string(value)

  defp correlation_string(value) when is_binary(value) do
    if String.valid?(value) do
      value |> String.replace(<<0>>, "") |> String.slice(0, @max_correlation_length)
    end
  end

  defp correlation_string(_other), do: nil
end
