defmodule GoodBase.Issues do
  @moduledoc """
  Local and GoodIssues Cloud error tracking for GoodBase.

  Server exceptions (Phoenix, LiveView, PgFlow, OTP crashes) and browser
  JavaScript errors are normalized into `GoodBase.Issues.Event` structs,
  grouped locally in `issues_errors` / `issues_occurrences`, and forwarded to
  GoodIssues Cloud via `GoodissuesEx` when cloud credentials are configured.

  Use `report/3` and `report_message/2` to report caught errors explicitly.
  Query and status-management functions (`list_errors/1`, `get_error/1`,
  `resolve_error/1`, `reopen_error/1`, `set_muted/2`, `delete_error/1`) take
  no scope; superadmin authorization lives in `GoodBase.IssuesWeb`.
  """

  import Ecto.Query

  alias GoodBase.Issues.{
    CloudForwarder,
    Dispatcher,
    Error,
    Event,
    Fingerprint,
    Occurrence,
    Sanitizer
  }

  alias GoodBase.Repo

  @list_options [:status, :source, :kind, :muted, :search, :since, :until, :before, :limit]
  @default_limit 50
  @max_limit 100
  @default_occurrence_limit 20

  @doc """
  Reports an exception (or caught reason) with an optional stacktrace and
  metadata options (`:context`, `:breadcrumbs`, `:correlation_id`, `:trace_id`,
  `:account_id`, `:user_id`, `:kind`, `:async`).
  """
  @spec report(term(), Exception.stacktrace(), keyword()) :: :ok
  def report(exception_or_reason, stacktrace \\ [], opts \\ []) do
    error_kind = Keyword.get(opts, :error_kind, :error)
    frames = Sanitizer.format_stacktrace(stacktrace)
    {source_function, source_line} = Fingerprint.source_location(frames)
    kind = Keyword.get(opts, :kind) || derive_kind(error_kind, exception_or_reason, stacktrace)
    reason = Exception.format_banner(error_kind, exception_or_reason, stacktrace)
    fingerprint = Fingerprint.server(kind, source_function, source_line)

    event = %Event{
      source: "server",
      kind: Sanitizer.cap_field(kind, "error"),
      reason: Sanitizer.sanitize_message(reason),
      source_line: Sanitizer.cap_field(source_line),
      source_function: Sanitizer.cap_field(source_function),
      fingerprint: fingerprint,
      stacktrace: %{lines: frames},
      context: Sanitizer.sanitize_context(Keyword.get(opts, :context, %{})),
      breadcrumbs: Sanitizer.sanitize_breadcrumbs(Keyword.get(opts, :breadcrumbs, [])),
      correlation_id: Keyword.get(opts, :correlation_id) || logger_request_id(),
      trace_id: Keyword.get(opts, :trace_id),
      account_id: Keyword.get(opts, :account_id),
      user_id: Keyword.get(opts, :user_id),
      occurred_at: DateTime.utc_now()
    }

    Dispatcher.dispatch(event, Keyword.take(opts, [:async]))
  end

  @doc """
  Reports a plain message as a `"message"` error event with optional `:context`,
  `:breadcrumbs`, `:correlation_id`, `:trace_id`, `:account_id`, `:user_id`,
  `:source_function`, `:source_line`, and `:async`.
  """
  @spec report_message(String.t(), keyword()) :: :ok
  def report_message(message, opts \\ []) when is_binary(message) do
    reason = Sanitizer.sanitize_message(message)
    kind = Keyword.get(opts, :kind, "message")
    source_function = Sanitizer.cap_field(Keyword.get(opts, :source_function, "-"))
    source_line = Sanitizer.cap_field(Keyword.get(opts, :source_line, "-"))
    fingerprint = Fingerprint.server(kind, source_function, "#{source_line}:#{reason}")

    event = %Event{
      source: "server",
      kind: Sanitizer.cap_field(kind, "message"),
      reason: reason,
      source_line: source_line,
      source_function: source_function,
      fingerprint: fingerprint,
      stacktrace: %{lines: []},
      context: Sanitizer.sanitize_context(Keyword.get(opts, :context, %{})),
      breadcrumbs: Sanitizer.sanitize_breadcrumbs(Keyword.get(opts, :breadcrumbs, [])),
      correlation_id: Keyword.get(opts, :correlation_id) || logger_request_id(),
      trace_id: Keyword.get(opts, :trace_id),
      account_id: Keyword.get(opts, :account_id),
      user_id: Keyword.get(opts, :user_id),
      occurred_at: DateTime.utc_now()
    }

    Dispatcher.dispatch(event, Keyword.take(opts, [:async]))
  end

  @doc """
  Lists grouped errors, newest `last_occurrence_at` first.

  Supported options: `:status`, `:source`, `:kind`, `:muted`, `:search`,
  `:since`, `:until`, `:before` (`{last_occurrence_at, id}`), and `:limit`.
  """
  @spec list_errors(keyword()) :: [Error.t()]
  def list_errors(opts \\ []) do
    case Keyword.keys(opts) -- @list_options do
      [] -> :ok
      unknown -> raise ArgumentError, "unknown option(s) #{inspect(unknown)}"
    end

    limit = (opts[:limit] || @default_limit) |> max(1) |> min(@max_limit)

    opts
    |> Keyword.delete(:limit)
    |> Enum.reduce(Error, &filter_error/2)
    |> order_by([e], desc: e.last_occurrence_at, desc: e.id)
    |> limit(^limit)
    |> Repo.all()
  end

  @doc "Fetches a grouped error by UUID, returning `{:error, :not_found}` for unknown or malformed IDs."
  @spec get_error(term()) :: {:ok, Error.t()} | {:error, :not_found}
  def get_error(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Error{} = error <- Repo.get(Error, uuid) do
      {:ok, error}
    else
      _missing -> {:error, :not_found}
    end
  end

  @doc "Lists occurrences for an error, newest first."
  @spec list_occurrences(Ecto.UUID.t(), keyword()) :: [Occurrence.t()]
  def list_occurrences(error_id, opts \\ []) do
    limit = (opts[:limit] || @default_occurrence_limit) |> max(1) |> min(@max_limit)

    query =
      from(o in Occurrence,
        where: o.error_id == ^error_id,
        order_by: [desc: o.inserted_at, desc: o.id],
        limit: ^limit
      )

    query =
      case opts[:before] do
        {at, id} ->
          where(query, [o], o.inserted_at < ^at or (o.inserted_at == ^at and o.id < ^id))

        _other ->
          query
      end

    Repo.all(query)
  end

  @doc "Marks an error as resolved."
  @spec resolve_error(Error.t()) :: {:ok, Error.t()} | {:error, Ecto.Changeset.t()}
  def resolve_error(%Error{} = error) do
    error |> Error.update_changeset(%{status: "resolved"}) |> Repo.update()
  end

  @doc "Reopens a resolved error."
  @spec reopen_error(Error.t()) :: {:ok, Error.t()} | {:error, Ecto.Changeset.t()}
  def reopen_error(%Error{} = error) do
    error |> Error.update_changeset(%{status: "unresolved"}) |> Repo.update()
  end

  @doc "Sets whether an error is muted and syncs its fingerprint in `CloudForwarder`'s ETS mute cache."
  @spec set_muted(Error.t(), boolean()) :: {:ok, Error.t()} | {:error, Ecto.Changeset.t()}
  def set_muted(%Error{} = error, muted) when is_boolean(muted) do
    case error |> Error.update_changeset(%{muted: muted}) |> Repo.update() do
      {:ok, updated} ->
        CloudForwarder.set_muted(updated.fingerprint, muted)
        {:ok, updated}

      error_result ->
        error_result
    end
  end

  @doc "Deletes a grouped error and cascades to its occurrences."
  @spec delete_error(Error.t()) :: {:ok, Error.t()} | {:error, Ecto.Changeset.t()}
  def delete_error(%Error{} = error) do
    case Repo.delete(error) do
      {:ok, deleted} ->
        CloudForwarder.set_muted(deleted.fingerprint, false)
        {:ok, deleted}

      error_result ->
        error_result
    end
  end

  @doc "Returns distinct stored error kinds, sorted alphabetically."
  @spec kinds() :: [String.t()]
  def kinds do
    from(e in Error, distinct: true, select: e.kind, order_by: [asc: e.kind])
    |> Repo.all()
  end

  defp filter_error({_key, nil}, query), do: query
  defp filter_error({:status, status}, query), do: where(query, [e], e.status == ^status)
  defp filter_error({:source, source}, query), do: where(query, [e], e.source == ^source)
  defp filter_error({:kind, kind}, query), do: where(query, [e], e.kind == ^kind)
  defp filter_error({:muted, muted}, query), do: where(query, [e], e.muted == ^muted)
  defp filter_error({:since, since}, query), do: where(query, [e], e.last_occurrence_at >= ^since)
  defp filter_error({:until, until}, query), do: where(query, [e], e.last_occurrence_at <= ^until)

  defp filter_error({:search, term}, query) when is_binary(term) and term != "" do
    escaped = escape_like(term)
    pattern = "%#{escaped}%"

    where(
      query,
      [e],
      ilike(e.reason, ^pattern) or ilike(e.kind, ^pattern) or ilike(e.source_function, ^pattern) or
        ilike(e.source_line, ^pattern)
    )
  end

  defp filter_error({:search, _other}, query), do: query

  defp filter_error({:before, {at, id}}, query) do
    where(query, [e], e.last_occurrence_at < ^at or (e.last_occurrence_at == ^at and e.id < ^id))
  end

  defp escape_like(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end

  defp derive_kind(:error, reason, stacktrace) do
    %module{} = Exception.normalize(:error, reason, stacktrace)
    inspect(module)
  end

  defp derive_kind(kind, _reason, _stacktrace), do: Atom.to_string(kind)

  defp logger_request_id do
    case Logger.metadata()[:request_id] do
      id when is_binary(id) and id != "" -> id
      _other -> nil
    end
  end
end
