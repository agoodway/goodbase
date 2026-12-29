defmodule GoodBase.Repo.RedactedLog do
  @moduledoc """
  Keeps secrets out of the Ecto query log.

  Ecto logs a write's parameters as they were before their types dumped them,
  so an encrypted field logs its plaintext and `redact: true` does not hide it.
  `GoodBase.Repo` passes each insert or update through `opts/3`. When the schema
  has a field with `redact: true` or an encrypted type, `opts/3`
  turns off Ecto's log line for it, and `handle_event/4` logs the same line at
  the same level with the parameter list redacted. Only the log level goes
  into the telemetry options, never the record's plaintext values.

  Boruta's schemas mark no field, so its tables are named here. Writes to
  `oauth_tokens` and `oauth_clients` hold tokens, codes and private keys.
  Queries find a token or code by its value, so `query_opts/3` redacts the
  parameters of every query on `oauth_tokens`. A raw `Repo.query/3` is logged
  as it is.
  """
  require Logger

  alias Ecto.Adapters.SQL
  alias GoodBase.Vault.Encrypted

  @event [:goodbase, :repo, :query]
  @option :goodbase_redacted_log
  @redacted "[REDACTED]"
  @token_table "oauth_tokens"
  @secret_tables [@token_table, "oauth_clients"]

  @doc "Attaches `handle_event/4` to the repo's query event. Called once when `:goodbase` starts."
  @spec attach() :: :ok | {:error, :already_exists}
  def attach, do: :telemetry.attach({__MODULE__, :log}, @event, &__MODULE__.handle_event/4, nil)

  @doc """
  The options for writing `changeset_or_struct` with `repo`: unchanged unless
  the schema has sensitive fields and the query would be logged.
  """
  @spec opts(module(), Ecto.Changeset.t() | struct(), keyword()) :: keyword()
  def opts(repo, changeset_or_struct, opts) do
    if sensitive?(changeset_or_struct), do: redact(repo, opts), else: opts
  end

  @doc "The options for running `query` with `repo`: unchanged unless it reads or changes tokens."
  @spec query_opts(module(), Ecto.Query.t(), keyword()) :: keyword()
  def query_opts(repo, %Ecto.Query{from: %{source: {@token_table, _}}}, opts),
    do: redact(repo, opts)

  def query_opts(_repo, _query, opts), do: opts

  defp redact(repo, opts) do
    case level(repo, opts) do
      level when level in [false, nil] ->
        opts

      level ->
        telemetry_options =
          opts |> Keyword.get(:telemetry_options, []) |> Keyword.put(@option, level)

        Keyword.merge(opts, log: false, telemetry_options: telemetry_options)
    end
  end

  defp level(repo, opts) do
    case Keyword.get(opts, :log, true) do
      true -> Keyword.get(repo.config(), :log, :debug)
      level -> level
    end
  end

  defp sensitive?(%Ecto.Changeset{data: data}), do: sensitive?(data)

  defp sensitive?(%schema{}) do
    if function_exported?(schema, :__schema__, 1) do
      redact = schema.__schema__(:redact_fields)

      schema.__schema__(:source) in @secret_tables or
        Enum.any?(schema.__schema__(:fields), &secret?(schema, &1, redact))
    else
      false
    end
  end

  defp sensitive?(_), do: false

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
      nil ->
        :ok

      level ->
        Logger.log(level, fn -> line(measurements, metadata) end,
          ansi_color: color(metadata.query)
        )
    end
  end

  defp line(measurements, metadata) do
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
      inspect(@redacted),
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
