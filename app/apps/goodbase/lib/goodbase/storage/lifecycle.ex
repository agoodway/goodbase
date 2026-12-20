defmodule GoodBase.Storage.Lifecycle do
  @moduledoc """
  Hooks for validated uploads and database changes. Unscoped uploads may
  pass nil as the scope. Return an error before upload to veto storage.
  After callbacks run alongside the database write, so enqueue durable work
  in the same transaction. Object storage is external. A rollback cannot
  undo a PUT or revoke an issued URL.
  """
  alias GoodBase.Accounts.Scope
  alias GoodBase.Hooks
  alias GoodBase.Hooks.{Context, Definition, Dispatcher, Error, Runtime}
  alias GoodBase.Storage.StoredFile

  @behaviour Hooks.Source
  @events [before_upload: :check, after_confirm: :action, after_delete: :action]

  @impl true
  def hooks do
    for scope <- [:account, :installation], {event, kind} <- @events do
      %Definition{
        key: key(scope, event),
        version: 1,
        scope: scope,
        consumers: if(scope == :account, do: [:host, :plugin], else: [:host]),
        kind: kind,
        input: input(kind)
      }
    end
  end

  defp key(scope, event), do: "storage.#{scope}.#{event}"
  defp input(:check), do: %{"uploader" => :string, "byte_size" => :integer}
  defp input(:action), do: %{"file_id" => :string, "uploader" => :string}

  @callback before_upload(Scope.t() | nil, module(), map()) :: :ok | {:error, term()}
  @callback after_confirm(Scope.t() | nil, StoredFile.t()) :: :ok
  @callback after_delete(Scope.t() | nil, StoredFile.t()) :: :ok
  @optional_callbacks before_upload: 3, after_confirm: 2, after_delete: 2

  defp modules do
    extras =
      for {_, mod} <- Application.get_env(:goodbase, :extra_storage_hooks, []),
          mod != false,
          do: mod

    extras ++ Keyword.get(Application.get_env(:goodbase, GoodBase.Storage, []), :hooks, [])
  end

  @doc "Rejects hooks that implement no storage callback."
  @spec validate!() :: :ok
  def validate! do
    Enum.each(modules(), &validate_hook!/1)
  end

  @doc "Checks configured storage callbacks against a candidate runtime before publication."
  @spec validate_overlap!(Runtime.t()) :: :ok
  def validate_overlap!(rt), do: validate_overlap!(rt, modules())

  defp validate_overlap!(rt, modules) do
    for {event, arity} <- __MODULE__.behaviour_info(:callbacks),
        scope <- [:account, :installation],
        h <- Map.get(rt.catalog.handlers, key(scope, event), []),
        {mod, slot} <- Enum.with_index(modules),
        Code.ensure_loaded?(mod) and function_exported?(mod, event, arity),
        {mod, event} in h.legacy or (h.owner == :host and h.id == "storage.#{event}.slot_#{slot}") do
      raise ArgumentError,
            "#{h.key} #{inspect(h.provider)} #{h.id} overlaps storage slot #{slot} #{inspect(mod)}.#{event}/#{arity}"
    end

    :ok
  end

  defp validate_hook!(mod) do
    unless is_atom(mod) and Code.ensure_loaded?(mod) and
             Enum.any?(__MODULE__.behaviour_info(:callbacks), fn {f, a} ->
               function_exported?(mod, f, a)
             end),
           do: raise(ArgumentError, "invalid storage hook #{inspect(mod)}")
  end

  @doc "Runs only the configured legacy callbacks in registration order until an error."
  @spec run(atom(), list()) :: :ok | {:error, term()}
  def run(event, args) do
    run_legacy(modules(), event, args)
  end

  @doc "Checks validated uploads before presigning or writing any object."
  @spec check_upload(Scope.t() | nil, term(), module(), map()) :: :ok | {:error, term()}
  def check_upload(scope, account_id, uploader, attrs) do
    {rt, modules} = snapshot()

    with :ok <- run_legacy(modules, :before_upload, [scope, uploader, attrs]) do
      dispatch(rt, scope, account_id, :before_upload, fn ctx, key ->
        Dispatcher.check(rt, ctx, key, %{
          "uploader" => uploader.key(),
          "byte_size" => attrs.byte_size
        })
      end)
    end
  end

  @doc "Runs storage actions inside the transaction that changed the file."
  @spec after_write(:after_confirm | :after_delete, Scope.t() | nil, StoredFile.t()) ::
          :ok | {:error, term()}
  def after_write(event, scope, file) do
    {rt, modules} = snapshot()
    :ok = run_legacy(modules, event, [scope, file])

    dispatch(rt, scope, file.account_id, event, fn ctx, key ->
      Dispatcher.action(rt, ctx, key, %{"file_id" => file.id, "uploader" => file.uploader})
    end)
  end

  defp snapshot do
    rt = Hooks.runtime()
    modules = modules()
    :ok = validate_overlap!(rt, modules)
    {rt, modules}
  end

  # An administrative or unscoped override cannot establish a tenant.
  defp dispatch(rt, scope, account_id, event, fun) do
    ctx = %Context{scope: scope, account_id: account_id}
    level = if is_nil(account_id), do: :installation, else: :account
    key = key(level, event)

    cond do
      selected_account(scope) != account_id ->
        :ok

      Map.get(rt.catalog.handlers, key, []) == [] ->
        :ok

      not Map.has_key?(rt.catalog.sources, __MODULE__) ->
        raise ArgumentError, "#{key} requires #{inspect(__MODULE__)} as its hook source"

      true ->
        case fun.(ctx, key) do
          {:error, %Error{code: :rejected, reason: reason}} -> {:error, reason}
          result -> result
        end
    end
  end

  defp selected_account(%Scope{account: %{id: id}}), do: id
  defp selected_account(_), do: nil

  defp run_legacy(modules, event, args) do
    modules
    |> Enum.filter(&(Code.ensure_loaded?(&1) and function_exported?(&1, event, length(args))))
    |> Enum.reduce_while(:ok, fn mod, :ok ->
      case apply(mod, event, args) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end
end
