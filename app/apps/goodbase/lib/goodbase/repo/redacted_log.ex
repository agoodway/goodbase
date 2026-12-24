defmodule GoodBase.Repo.RedactedLog do
  @moduledoc """
  Keeps secrets out of the Ecto query log.

  Ecto logs a write's parameters as they were before their types dumped them,
  so an encrypted field logs its plaintext and `redact: true` does not hide it.
  `GoodBase.Repo` passes each insert or update through `opts/3`. When the write
  holds a value of a field with `redact: true` or an encrypted type, `opts/3`
  turns off Ecto's log line for it, and `handle_event/4` logs the same line at
  the same level with those values shown as `"[REDACTED]"`.
  """
  require Logger

  alias Ecto.Adapters.SQL
  alias GoodBase.Vault.Encrypted

  @event [:goodbase, :repo, :query]
  @option :goodbase_redacted_log
  @redacted "[REDACTED]"

  @doc "Attaches `handle_event/4` to the repo's query event. Called once when `:goodbase` starts."
  @spec attach() :: :ok | {:error, :already_exists}
  def attach, do: :telemetry.attach({__MODULE__, :log}, @event, &__MODULE__.handle_event/4, nil)

  @doc """
  The options for writing `changeset_or_struct` with `repo`: unchanged unless
  the write holds a secret and the query would be logged.
  """
  @spec opts(module(), Ecto.Changeset.t() | struct(), keyword()) :: keyword()
  def opts(repo, changeset_or_struct, opts) do
    with [_ | _] = secrets <- secrets(changeset_or_struct),
         level when level not in [false, nil] <- level(repo, opts) do
      telemetry_options =
        opts |> Keyword.get(:telemetry_options, []) |> Keyword.put(@option, {level, secrets})

      Keyword.merge(opts, log: false, telemetry_options: telemetry_options)
    else
      _ -> opts
    end
  end

  defp level(repo, opts) do
    case Keyword.get(opts, :log, true) do
      true -> Keyword.get(repo.config(), :log, :debug)
      level -> level
    end
  end

  # An insert also writes the secrets already set on the changeset's data.
  defp secrets(%Ecto.Changeset{data: %schema{} = data, changes: changes}),
    do: secrets(schema, [data, changes])

  defp secrets(%schema{} = struct), do: secrets(schema, [struct])
  defp secrets(_other), do: []

  defp secrets(schema, sources) do
    if function_exported?(schema, :__schema__, 1) do
      redact = schema.__schema__(:redact_fields)
      fields = Enum.filter(schema.__schema__(:fields), &secret?(schema, &1, redact))

      for source <- sources,
          field <- fields,
          value = Map.get(source, field),
          value != nil,
          uniq: true,
          do: value
    else
      []
    end
  end

  defp secret?(schema, field, redact) do
    field in redact or
      match?(
        {:parameterized, {type, _}} when type in [Encrypted.Binary, Encrypted.Map],
        schema.__schema__(:type, field)
      )
  end

  @doc false
  def handle_event(@event, measurements, metadata, _config) do
    case Keyword.get(metadata[:options] || [], @option) do
      {level, secrets} ->
        Logger.log(level, fn -> line(measurements, metadata, secrets) end,
          ansi_color: color(metadata.query)
        )

      nil ->
        :ok
    end
  end

  # The same line as `Ecto.Adapters.SQL` logs, with the secrets redacted.
  defp line(measurements, metadata, secrets) do
    params =
      Enum.map(
        metadata.cast_params || metadata.params,
        &if(&1 in secrets, do: @redacted, else: &1)
      )

    [
      "QUERY ",
      if(match?({:ok, _}, metadata.result), do: "OK", else: "ERROR"),
      if(metadata.source, do: " source=#{inspect(metadata.source)}", else: ""),
      time("db", measurements[:query_time], true),
      time("decode", measurements[:decode_time], false),
      time("queue", measurements[:queue_time], false),
      time("idle", measurements[:idle_time], true),
      ?\n,
      metadata.query,
      ?\s,
      inspect(params, charlists: false),
      stacktrace(metadata)
    ]
  end

  defp time(_label, nil, _force), do: []

  defp time(label, time, force) do
    ms = div(System.convert_time_unit(time, :native, :microsecond), 100) / 10
    if force or ms > 0, do: [?\s, label, ?=, :io_lib_format.fwrite_g(ms), "ms"], else: []
  end

  defp stacktrace(%{stacktrace: [_ | _] = stacktrace, repo: repo}) do
    stacktrace
    |> SQL.first_non_ecto_stacktrace(%{repo: repo}, 1)
    |> Enum.map(fn {module, function, arity, info} ->
      at =
        if info[:file], do: [", at: ", info[:file], ?:, Integer.to_string(info[:line])], else: []

      [
        ?\n,
        IO.ANSI.light_black(),
        "↳ ",
        Exception.format_mfa(module, function, arity),
        at,
        IO.ANSI.reset()
      ]
    end)
  end

  defp stacktrace(_metadata), do: []

  defp color("INSERT" <> _), do: :green
  defp color("UPDATE" <> _), do: :yellow
  defp color(_query), do: nil
end
