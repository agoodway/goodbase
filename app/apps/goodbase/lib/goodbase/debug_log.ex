defmodule GoodBase.DebugLog do
  @moduledoc """
  A database-backed log of selected `:telemetry` events, for the people who
  operate the installation.

  Producers emit plain telemetry events and never call this module. Each app
  says what it wants captured from its own `Application.start/2`:

      GoodBase.DebugLog.register(
        handlers: [MyApp.DebugLog.StripeHandler],
        capture: [[:my_app, :mailer, :send, :stop], [:my_app, :import, :exception]],
        redact_keys: ["ssn"]
      )

  `GoodBase.DebugLog.Writer` stores the events. Whether it runs is the
  `:enabled` setting (see `GoodBase.DebugLog.Settings`).

  `list/1` and `get/1` read entries. They take no scope: authorisation is the
  web layer's job, and from a console they are open.
  """

  import Ecto.Query

  alias GoodBase.DebugLog.{Entry, Registry, Writer}
  alias GoodBase.Repo

  @list_options [:event, :level, :account_id, :correlation_id, :since, :until, :before, :limit]
  @default_limit 50
  @max_limit 100

  @doc """
  Adds to what the debug log captures. Call it at application start.

  ## Options

    * `:handlers` - modules implementing `GoodBase.DebugLog.Handler`
    * `:capture` - telemetry events to store as they are, through the
      generic handler (`GoodBase.DebugLog.Handlers.Generic`)
    * `:redact_keys` - extra keys whose values are replaced with
      `"[REDACTED]"` in every entry, matched as case-insensitive substrings

  Calls accumulate, and registering the same thing twice changes nothing.
  If the writer is running the new events are captured from now on; if the
  debug log is disabled the registration is stored and nothing else happens.

  Raises `ArgumentError` for an unknown option, a module that is not a
  handler, a malformed event name, and an event the debug log refuses to
  capture (its own events and `[:goodbase, :repo, ...]`).
  """
  @spec register(keyword()) :: :ok
  def register(opts) do
    :ok = Registry.register(opts)

    if Process.whereis(Writer), do: Writer.sync()
    :ok
  end

  @doc """
  Removes all debug log registrations previously registered with `owner: owner`
  and syncs the writer if running. Safe to call during `terminate/2` or after a
  failed `init/1` even when nothing was registered for `owner`.
  """
  @spec unregister(term()) :: :ok
  def unregister(owner) do
    :ok = Registry.unregister(owner)

    if Process.whereis(Writer), do: Writer.sync()
    :ok
  end

  @doc """
  The stored name of a telemetry event: its atoms joined with dots.

      iex> GoodBase.DebugLog.event_name([:my_app, :mailer, :send, :stop])
      "my_app.mailer.send.stop"
  """
  @spec event_name(:telemetry.event_name()) :: String.t()
  def event_name(event) when is_list(event), do: Enum.map_join(event, ".", &Atom.to_string/1)

  @doc "The stored names of every registered event, sorted, for filter lists."
  @spec events() :: [String.t()]
  def events do
    Registry.handlers()
    |> Enum.flat_map(& &1.events())
    |> Enum.map(&event_name/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  Lists entries, newest first.

  ## Options

    * `:event` - a stored event name, such as `"my_app.mailer.send.stop"`
    * `:level` - `"debug"`, `"info"`, `"warning"` or `"error"`
    * `:account_id` - an account's id
    * `:correlation_id` - a correlation id
    * `:since`, `:until` - `DateTime`s bounding `occurred_at`, both inclusive
    * `:before` - `{occurred_at, id}` of the last entry of the previous page;
      only entries after it in the listing are returned
    * `:limit` - how many to return, from 1 to 100 (default 50)

  An option set to `nil` is ignored.
  """
  @spec list(keyword()) :: [Entry.t()]
  def list(opts \\ []) do
    case Keyword.keys(opts) -- @list_options do
      [] -> :ok
      unknown -> raise ArgumentError, "unknown option(s) #{inspect(unknown)}"
    end

    limit = (opts[:limit] || @default_limit) |> max(1) |> min(@max_limit)

    opts
    |> Keyword.delete(:limit)
    |> Enum.reduce(Entry, &filter/2)
    |> order_by([e], desc: e.occurred_at, desc: e.id)
    |> limit(^limit)
    |> Repo.all()
  end

  defp filter({_option, nil}, query), do: query
  defp filter({:event, event}, query), do: where(query, [e], e.event == ^event)
  defp filter({:level, level}, query), do: where(query, [e], e.level == ^level)
  defp filter({:account_id, id}, query), do: where(query, [e], e.account_id == ^id)
  defp filter({:correlation_id, id}, query), do: where(query, [e], e.correlation_id == ^id)
  defp filter({:since, since}, query), do: where(query, [e], e.occurred_at >= ^since)
  defp filter({:until, until}, query), do: where(query, [e], e.occurred_at <= ^until)

  # Keyset cursor over (occurred_at, id), so entries sharing a timestamp are
  # neither skipped nor repeated across pages.
  defp filter({:before, {at, id}}, query) do
    where(query, [e], e.occurred_at < ^at or (e.occurred_at == ^at and e.id < ^id))
  end

  @doc """
  Fetches one entry by id.

  Returns `{:error, :not_found}` for an unknown id and for a value that is
  not a UUID, so an id taken from a URL can be passed in as it is.
  """
  @spec get(term()) :: {:ok, Entry.t()} | {:error, :not_found}
  def get(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Entry{} = entry <- Repo.get(Entry, uuid) do
      {:ok, entry}
    else
      _missing -> {:error, :not_found}
    end
  end
end
