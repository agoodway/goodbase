defmodule GoodBase.Vault.Server do
  @moduledoc """
  Resolves every vault keyring at boot and publishes them to
  `:persistent_term`, so encrypting and decrypting never call a process.

  Resolution reads the registry, resolves each namespace's keyring, stops
  on any required namespace without an active key, and runs
  `GoodBase.Vault.KeyChecks`. Every problem is collected into one
  `GoodBase.Vault.BootError`, so a failed boot names them all. With
  `GOODBASE_OFFLINE_PLAN=1` the required and key checks are skipped, and a
  namespace whose keyring does not resolve is published without keys.

  `GoodBase.Vault.reload/0` resolves in the caller's process, which may own
  a database sandbox connection, and only publishes through this server.
  """

  use GenServer

  alias GoodBase.Vault.{BootError, Key, KeyChecks, Keyring, Namespace, Registry}

  @type entry :: %{
          namespace: Namespace.t(),
          keys: [Key.t()],
          active: Key.t() | nil,
          by_tag: %{binary() => Key.t()}
        }

  @doc false
  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, type: :worker}
  end

  @doc "Starts the server, which resolves and publishes every keyring before it returns."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The published keyring of `namespace`, or `:error` when it is not declared."
  @spec fetch(GoodBase.Vault.namespace()) :: {:ok, entry()} | :error
  def fetch(namespace) when is_binary(namespace) do
    case :persistent_term.get({GoodBase.Vault, namespace}, nil) do
      nil -> :error
      entry -> {:ok, Map.delete(entry, :required)}
    end
  end

  def fetch(_namespace), do: :error

  @doc "Whether the published `namespace` was required at its last resolution, or `nil` when undeclared."
  @spec required?(GoodBase.Vault.namespace()) :: boolean() | nil
  def required?(namespace) do
    case :persistent_term.get({GoodBase.Vault, namespace}, nil) do
      nil -> nil
      entry -> entry.required
    end
  end

  @doc """
  Resolves every keyring in the caller's process, then publishes them
  through the server. Raises `GoodBase.Vault.BootError` and keeps the
  published keyrings when resolution fails.
  """
  @spec reload() :: :ok
  def reload do
    entries = resolve!()

    if Process.whereis(__MODULE__),
      do: GenServer.call(__MODULE__, {:publish, entries}, :infinity),
      else: publish(entries)
  end

  @impl true
  def init(_opts) do
    resolve!() |> publish()
    {:ok, nil}
  end

  @impl true
  def handle_call({:publish, entries}, _from, state), do: {:reply, publish(entries), state}

  defp resolve! do
    offline? = System.get_env("GOODBASE_OFFLINE_PLAN") == "1"

    namespaces =
      case Registry.namespaces() do
        {:ok, namespaces} -> namespaces
        {:error, problems} -> raise BootError, problems: problems
      end

    {rings, problems} =
      Enum.reduce(namespaces, {[], []}, fn ns, {rings, problems} ->
        case Keyring.resolve(ns) do
          {:ok, keys} ->
            required? = required?(ns, offline?)
            {[{ns, keys, required?} | rings], problems ++ missing(ns, keys, required?, offline?)}

          {:error, _more} when offline? ->
            {[{ns, [], false} | rings], problems}

          {:error, more} ->
            {rings, problems ++ more}
        end
      end)

    rings = Enum.reverse(rings)

    problems =
      if offline?,
        do: problems,
        else: problems ++ KeyChecks.verify(Enum.map(rings, fn {ns, keys, _} -> {ns, keys} end))

    if problems != [], do: raise(BootError, problems: problems)

    Enum.map(rings, &entry/1)
  end

  defp required?(%Namespace{required: :always}, _offline?), do: true

  defp required?(%Namespace{required: {module, function}}, false),
    do: apply(module, function, []) == true

  defp required?(%Namespace{}, _offline?), do: false

  defp missing(_ns, _keys, _required?, true), do: []
  defp missing(_ns, _keys, false, _offline?), do: []

  defp missing(ns, keys, true, false) do
    if Enum.any?(keys, &(&1.state == :active)) do
      []
    else
      ["vault namespace #{inspect(ns.id)} is required but has no key; set #{env_hint(ns)}"]
    end
  end

  defp env_hint(%Namespace{key: :dedicated} = ns) do
    {env, _previous} = Namespace.dedicated_env(ns.id)

    Enum.join([env | legacy_env(ns)], " or ") <>
      " (this namespace does not use a key derived from GOODBASE_VAULT_KEY)"
  end

  defp env_hint(ns), do: Enum.join(["GOODBASE_VAULT_KEY" | legacy_env(ns)], " or ")

  defp legacy_env(%Namespace{legacy_env: {env, _previous}}), do: [env]
  defp legacy_env(_ns), do: []

  defp entry({ns, keys, required?}) do
    %{
      namespace: ns,
      keys: keys,
      active: Enum.find(keys, &(&1.state == :active)),
      by_tag: keys |> Enum.reverse() |> Map.new(&{&1.tag, &1}),
      required: required?
    }
  end

  defp publish(entries) do
    ids = entries |> Enum.map(& &1.namespace.id) |> Enum.sort()
    previous = :persistent_term.get({GoodBase.Vault, :namespaces}, [])

    Enum.each(entries, &:persistent_term.put({GoodBase.Vault, &1.namespace.id}, &1))
    :persistent_term.put({GoodBase.Vault, :namespaces}, ids)
    Enum.each(previous -- ids, &:persistent_term.erase({GoodBase.Vault, &1}))

    :telemetry.execute([:goodbase, :vault, :boot], %{namespaces: length(ids)}, %{})
    :ok
  end
end
