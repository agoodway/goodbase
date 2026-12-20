defmodule GoodBase.Plugins.Activation do
  @moduledoc """
  Account plugin state and execution gates. Callers authorize domain operations separately.
  Configure the Phase 1 activation port as `{GoodBase.Plugins.Activation, nil}`.
  """
  @behaviour GoodBase.Hooks.Activation
  alias GoodBase.Hooks
  alias GoodBase.Hooks.{Binding, Context, Event, Target}

  alias GoodBase.Plugins.{
    ActivationCatalog,
    Cache,
    Lease,
    Management,
    Reconciler,
    Settings,
    Store
  }

  alias GoodBase.Repo

  @doc "Lists admitted plugins and persisted orphans."
  def list(scope), do: Management.read(scope, nil, :list)
  @doc "Reads a redacted account projection."
  def get(scope, id), do: Management.read(scope, id, :get)
  @doc "Enables an explicitly approved configuration."
  def enable(scope, id, attrs, revision),
    do: Management.change(scope, id, :enable, attrs, revision)

  @doc "Replaces an enabled configuration."
  def configure(scope, id, attrs, revision),
    do: Management.change(scope, id, :configure, attrs, revision)

  @doc "Retires work without removing configuration."
  def disable(scope, id, revision), do: Management.change(scope, id, :disable, nil, revision)

  @doc "For rule writers after locking account access. Returns reserved plugin override keys."
  def reservations(account) do
    with true <- Repo.in_transaction?(),
         :ok <- Store.exclusive(account) do
      Management.override_keys(Store.rows(account))
    else
      false -> {:error, :invalid_state}
      error -> error
    end
  end

  @doc "Selects installed plugin handlers for a trusted account context."
  def select(ctx, key) do
    with true <- Context.valid?(ctx, :account),
         {:ok, list} <- Hooks.handlers(key) do
      select(ctx.account_id, for(h <- list, h.owner != :host, do: Map.put(h, :key, key)), nil)
    else
      false -> {:error, :unauthorized}
      :error -> {:error, :not_found}
    end
  end

  @impl true
  def select(account, candidates, _) do
    Store.safe(fn -> selected(account, candidates) end)
  end

  defp selected(account, candidates) do
    with :ok <- Store.access(account) do
      groups = Enum.group_by(candidates, & &1.owner)

      Enum.reduce_while(Store.rows(account), {:ok, []}, fn row, {:ok, acc} ->
        match_row(row, groups[{:plugin, row.plugin_id}], acc)
      end)
    end
  end

  defp match_row(%{mode: :installation}, nil, acc), do: {:cont, {:ok, acc}}

  defp match_row(row, nil, acc) do
    case ActivationCatalog.compatible(row) do
      {:ok, _} -> {:cont, {:ok, acc}}
      _ -> {:halt, {:error, {:unavailable, :catalog}}}
    end
  end

  defp match_row(row, handlers, acc) do
    case ActivationCatalog.lookup(row) do
      {:ok, entry} ->
        approved = Cache.approved(row, entry)

        selected =
          for h <- handlers,
              MapSet.member?(approved, h.id),
              do: {{h.key, h.owner, h.id}, reference(row)}

        {:cont, {:ok, selected ++ acc}}

      _ ->
        {:halt, {:error, {:unavailable, :catalog}}}
    end
  end

  @doc "Resolves an operation under the current transaction's account locks."
  def pin(account, id, cap) do
    ref = reference(Store.get(account, id))
    with {:ok, _} <- check(ref, cap), do: {:ok, ref}
  end

  @doc "Pins the binding generation without configuration."
  def reference(row),
    do: %Binding{account_id: row.account_id, plugin_id: row.plugin_id, generation: row.generation}

  @impl true
  def current?(%Binding{plugin_id: p} = ref, {_, {:plugin, p}, cap}, _) do
    case check(ref, cap) do
      {:ok, _} -> true
      {:error, :stale_binding} -> false
      error -> error
    end
  end

  def current?(_, _, _), do: false

  @doc "Rechecks a pinned capability. For a write call inside its transaction."
  def validate(ctx, ref, cap) do
    with :ok <- identity(ctx, ref), {:ok, _} <- check(ref, cap), do: :ok
  end

  defp identity(%Context{account_id: a} = ctx, %{account_id: a}) do
    if Context.valid?(ctx, :account), do: :ok, else: {:error, :unauthorized}
  end

  defp identity(_, _), do: {:error, :unauthorized}

  @doc "Resolves an approved capability without disclosing configuration."
  @spec resolve(:installation | {:account, Ecto.UUID.t()}, String.t(), String.t()) ::
          {:ok, map()} | {:error, :stale_binding | {:unavailable, atom()}}
  def resolve(target, id, cap) do
    with {:ok, {row, _}} <- resolve_row(target, id, cap), do: {:ok, pin(target, row)}
  end

  defp pin(target, row),
    do: %{
      target: target,
      plugin_id: row.plugin_id,
      mode: row.mode,
      contract_id: row.contract_id,
      generation: row.generation
    }

  defp resolve_row(target, id, cap) do
    Store.safe(fn ->
      with {:ok, row} <- target_row(target, id),
           true <- row.enabled and ActivationCatalog.current?(row),
           %{contract_id: contract} when contract == row.contract_id <-
             ActivationCatalog.entries()[id] do
        ready(row, row, cap)
      else
        {:error, _} = error -> error
        _ -> {:error, :stale_binding}
      end
    end)
  end

  defp target_row(:installation, id) do
    :ok = Store.installation_lock()
    {:ok, Store.installation(id)}
  end

  defp target_row({:account, account}, id) do
    with :ok <- Store.access(account), do: {:ok, Store.get(account, id)}
  end

  @doc "Checks a host worker against its pinned capability. Omits all secret references."
  def check(%{target: target, plugin_id: id} = ref, cap) do
    with {:ok, {row, entry}} <- resolve_row(target, id, cap) do
      if pin(target, row) == ref,
        do: {:ok, {%{row | secret_refs: %{}}, entry}},
        else: {:error, :stale_binding}
    end
  end

  def check(ref, cap) do
    with {:ok, {row, entry}} <- load(ref, cap), do: {:ok, {%{row | secret_refs: %{}}, entry}}
  end

  defp load(ref, cap) do
    result =
      Store.safe(fn ->
        with :ok <- Store.access(ref.account_id),
             do: ready(Store.get(ref.account_id, ref.plugin_id), ref, cap)
      end)

    if result == {:error, :stale_binding},
      do: Reconciler.count(:stale)

    result
  end

  defp ready(row, ref, cap) do
    with true <- row.enabled and row.generation == ref.generation and cap in row.capabilities,
         {:ok, entry} <- ActivationCatalog.lookup(row),
         true <- cap in entry.capabilities do
      {:ok, {row, entry}}
    else
      false -> {:error, :stale_binding}
      {:error, :stale_binding} = error -> error
      _ -> {:error, {:unavailable, :catalog}}
    end
  end

  @doc "Holds the account and binding locks through a local plugin observer transaction."
  @spec with_local_effect(Event.t(), Target.t(), (-> :ok | {:error, term()})) ::
          :ok | {:error, term()}
  def with_local_effect(_, %Target{owner: :host, rule: nil}, deliver), do: deliver.()

  def with_local_effect(
        %Event{account_id: account},
        %Target{
          owner: {:plugin, id},
          binding: %Binding{account_id: account, plugin_id: id} = ref,
          handler_id: cap,
          rule: nil
        },
        deliver
      ) do
    transaction = fn ->
      with {:ok, _} <- check(ref, cap), :ok <- deliver.(), do: {:ok, :applied}
    end

    case Repo.transact(transaction) do
      {:ok, :applied} -> :ok
      error -> error
    end
  end

  def with_local_effect(_, _, _), do: {:error, :unauthorized}

  @doc "Admits a single immediate effect after preparation. Optional check runs under the locks."
  def with_effect(ctx, ref, cap, fun, check \\ fn -> :ok end) do
    with :ok <- identity(ctx, ref), do: effect(ref, cap, nil, check, fun)
  end

  @doc "Host worker gate with a captured lease and a transaction-local authority check."
  def effect(ref, cap, lease, extra, fun) do
    with :ok <- Store.safe(&outside_transaction/0),
         {:ok, {row, entry}} <- load(ref, cap),
         {:ok, secrets} <- credentials(row, entry, cap),
         {:ok, :admitted} <-
           Store.safe(fn -> admit(ref, cap, lease, extra) end) do
      fun.(%{
        account_id: row.account_id,
        plugin_id: row.plugin_id,
        generation: row.generation,
        settings: row.settings,
        secrets: secrets
      })
    end
  end

  defp admit(ref, cap, lease, extra) do
    Repo.transact(fn ->
      with {:ok, _} <- check(ref, cap),
           :ok <- Lease.verify(lease),
           :ok <- extra.(),
           do: {:ok, :admitted}
    end)
  end

  defp outside_transaction do
    if Repo.in_transaction?(), do: {:error, :invalid_state}, else: :ok
  end

  defp credentials(row, entry, cap) do
    slots = Map.get(entry.grants, cap, [])

    case Settings.secrets(row, Map.take(row.secret_refs, slots), :resolve) do
      {:ok, _} = ok -> ok
      _ -> {:error, {:unavailable, :secret_provider}}
    end
  end
end
