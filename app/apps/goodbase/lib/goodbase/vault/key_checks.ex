defmodule GoodBase.Vault.KeyChecks do
  @moduledoc """
  Detects a valid key that is not the key that wrote a namespace's data.

  Each namespace keeps, in `vault_key_checks`, one row per key that has been
  active: a known constant encrypted with that key. At boot every row whose
  key is in the keyring must decrypt to the constant, and a namespace with
  rows must have at least one row from a configured key. A new active key
  gets its row only when the namespace passes, so a wrong key never records
  itself. `accept!/1` records the active key on purpose, after an operator
  has decided that data written by the old key is gone.

  Checks are skipped when the repo is not running or the table does not
  exist yet, as on a fresh install before `mix ecto.migrate`. When a query
  fails, the check retries after 1, 3 and 6 seconds
  (`config :goodbase, GoodBase.Vault, key_check_retry_ms: [...]`), then
  reports a problem, so boot fails rather than run with an unchecked key.
  """

  require Logger

  alias GoodBase.Repo
  alias GoodBase.Vault.{BootError, Key, Keyring, Namespace, NoKeyError, Registry}

  @retry_ms [1_000, 3_000, 6_000]

  @constant "goodbase.vault.check.v1"

  @doc """
  Checks every `{namespace, keys}` pair and records the active key of each
  namespace that passes. Returns one line per problem.
  """
  @spec verify([{Namespace.t(), [Key.t()]}]) :: [String.t()]
  def verify(rings) do
    case Enum.reject(rings, &match?({_ns, []}, &1)) do
      [] -> []
      rings -> verify_running(rings, repo_running?())
    end
  end

  defp verify_running(rings, true), do: guarded(fn -> run(rings) end)
  defp verify_running(_rings, false), do: []

  @doc """
  Records the namespace's active key as the key its data is written with,
  so the next boot accepts it. Raises when the namespace is undeclared, has
  no active key, or the key-check table is missing.
  """
  @spec accept!(GoodBase.Vault.namespace()) :: :ok
  def accept!(namespace) when is_binary(namespace) do
    ns = declared!(namespace)

    keys =
      case Keyring.resolve(ns) do
        {:ok, keys} -> keys
        {:error, problems} -> raise BootError, problems: problems
      end

    active =
      Enum.find(keys, &(&1.state == :active)) ||
        raise NoKeyError, namespace: namespace, reason: :no_key

    table?() || raise "the vault_key_checks table does not exist; run mix ecto.migrate first"

    case seal(active, namespace) do
      {:ok, check} -> insert!(namespace, active.id, check, :replace)
      :error -> raise "vault namespace #{inspect(namespace)}: key #{active.id} could not encrypt"
    end
  end

  defp declared!(namespace) do
    case Registry.namespaces() do
      {:ok, namespaces} ->
        Enum.find(namespaces, &(&1.id == namespace)) ||
          raise NoKeyError, namespace: namespace, reason: :undeclared

      {:error, problems} ->
        raise BootError, problems: problems
    end
  end

  defp repo_running?, do: is_pid(Process.whereis(Repo))

  defp guarded(fun) do
    retry_ms =
      :goodbase
      |> Application.get_env(GoodBase.Vault, [])
      |> Keyword.get(:key_check_retry_ms, @retry_ms)

    attempt(fun, retry_ms)
  end

  defp attempt(fun, retry_ms) do
    fun.()
  rescue
    error in [DBConnection.ConnectionError, DBConnection.OwnershipError, Postgrex.Error] ->
      case retry_ms do
        [delay | rest] ->
          Logger.warning(
            "Vault key checks could not read the database (#{describe(error)}); " <>
              "retrying in #{delay} ms"
          )

          Process.sleep(delay)
          attempt(fun, rest)

        [] ->
          [
            "vault key checks could not read the database (#{describe(error)}); " <>
              "the vault does not start without them. Fix the database, or set " <>
              "GOODBASE_OFFLINE_PLAN=1 to skip them"
          ]
      end
  end

  defp describe(%Postgrex.Error{postgres: %{code: code}}), do: "Postgrex.Error #{code}"
  defp describe(error), do: inspect(error.__struct__)

  defp run(rings) do
    if table?() do
      ids = Enum.map(rings, fn {ns, _keys} -> ns.id end)

      %{rows: rows} =
        Repo.query!(
          ~s[SELECT namespace, key_id, "check" FROM vault_key_checks WHERE namespace = ANY($1)],
          [ids]
        )

      rows = Enum.group_by(rows, &hd/1, &tl/1)
      Enum.flat_map(rings, fn {ns, keys} -> check(ns, keys, Map.get(rows, ns.id, [])) end)
    else
      []
    end
  end

  defp table? do
    Repo.query!("SELECT to_regclass('vault_key_checks') IS NOT NULL").rows == [[true]]
  end

  defp check(ns, keys, rows) do
    by_id = Map.new(keys, &{&1.id, &1})
    known = for [key_id, check] <- rows, key = by_id[key_id], do: {key, check}

    problems =
      for {key, check} <- known, not opens?(key, ns.id, check) do
        "vault namespace #{inspect(ns.id)}: the configured key #{key.id} is not the key " <>
          "that wrote this namespace's data; restore that key, or run " <>
          "mix goodbase.vault.accept_key #{ns.id}"
      end

    problems =
      if rows != [] and known == [] do
        [
          "vault namespace #{inspect(ns.id)} has data written by a key that is not configured; " <>
            "restore that key, or run mix goodbase.vault.accept_key #{ns.id}"
        ]
      else
        problems
      end

    if problems == [], do: record_active(ns, keys, rows), else: problems
  end

  defp record_active(ns, keys, rows) do
    with %Key{} = active <- Enum.find(keys, &(&1.state == :active)),
         false <- Enum.any?(rows, fn [key_id, _check] -> key_id == active.id end) do
      case seal(active, ns.id) do
        {:ok, check} ->
          insert!(ns.id, active.id, check, :nothing)
          []

        :error ->
          ["vault namespace #{inspect(ns.id)}: the active key #{active.id} could not encrypt"]
      end
    else
      _recorded_or_none -> []
    end
  end

  defp seal(key, namespace), do: Key.run(key, namespace, :encrypt, @constant)

  defp opens?(key, namespace, check),
    do: Key.run(key, namespace, :decrypt, check) == {:ok, @constant}

  defp insert!(namespace, key_id, check, conflict) do
    on_conflict =
      case conflict do
        :nothing ->
          "DO NOTHING"

        :replace ->
          ~s[DO UPDATE SET "check" = EXCLUDED."check", inserted_at = EXCLUDED.inserted_at]
      end

    Repo.query!(
      ~s[INSERT INTO vault_key_checks (namespace, key_id, "check", inserted_at) ] <>
        "VALUES ($1, $2, $3, timezone('UTC', now())) " <>
        "ON CONFLICT (namespace, key_id) " <> on_conflict,
      [namespace, key_id, check]
    )

    :ok
  end
end
