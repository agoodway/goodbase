defmodule GoodBase.Vault.Keyring do
  @moduledoc """
  Resolves a namespace's keyring from its key sources, in the order
  `GoodBase.Vault` documents:

    1. `config :goodbase, GoodBase.Vault, namespaces: %{"ns" => [ciphers: [...]]}`;
    2. the dedicated `GOODBASE_VAULT_KEY_<NS>` and its `_PREVIOUS`;
    3. the namespace's `:legacy_config` ciphers, then its `:legacy_env`
       variables through `GoodBase.EnvCiphers`, with their original tags;
    4. a key derived from `GOODBASE_VAULT_KEY` and
       `GOODBASE_VAULT_KEY_PREVIOUS`, unless the namespace has `key: :dedicated`;
    5. the namespace's `:key_source`.

  The first source with a key supplies the active key; its other keys and
  every key from later sources are decrypt-only. Problems from every source
  are collected and returned together. They name namespaces, variables and
  tags, never key material.
  """

  alias GoodBase.EnvCiphers
  alias GoodBase.Vault.Ciphers.AESGCM
  alias GoodBase.Vault.{Key, Namespace}
  alias GoodBase.Vault.KeySources.{Config, Derived, Env}

  @doc """
  The namespace's keys, the active key first. A namespace without any key
  resolves to `{:ok, []}`.
  """
  @spec resolve(Namespace.t()) :: {:ok, [Key.t()]} | {:error, [String.t()]}
  def resolve(%Namespace{} = ns) do
    {slots, problems} =
      [
        &config/1,
        &dedicated_env/1,
        &legacy_config/1,
        &legacy_env/1,
        &derived/1,
        &key_source/1
      ]
      |> Enum.map(& &1.(ns))
      |> Enum.unzip()

    {keys, duplicates} = slots |> assign_states() |> dedupe(ns)

    case List.flatten(problems) ++ duplicates do
      [] -> {:ok, Enum.sort_by(keys, &(&1.state != :active))}
      problems -> {:error, problems}
    end
  end

  @doc "A key's ID: the first 8 lowercase hex characters of its SHA-256."
  @spec key_id(binary()) :: String.t()
  def key_id(key) when is_binary(key),
    do: :crypto.hash(:sha256, key) |> Base.encode16(case: :lower) |> binary_part(0, 8)

  @doc "A `GoodBase.Vault.Ciphers.AESGCM` key for `namespace`, tagged `GBV1.<kid>`."
  @spec aes_key(GoodBase.Vault.namespace(), <<_::256>>, Key.state(), Key.source()) :: Key.t()
  def aes_key(namespace, <<_::256>> = key, state, source) do
    id = key_id(key)
    tag = "GBV1." <> id

    %Key{
      id: id,
      tag: tag,
      cipher: {AESGCM, key: key, tag: tag, namespace: namespace},
      state: state,
      source: source
    }
  end

  @doc "Whether `module` exports the `Cloak.Cipher` callbacks."
  @spec cipher?(module()) :: boolean()
  def cipher?(module) when is_atom(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :encrypt, 2) and
      function_exported?(module, :decrypt, 2) and function_exported?(module, :can_decrypt?, 2)
  end

  defp config(ns) do
    ciphers =
      :goodbase
      |> Application.get_env(GoodBase.Vault, [])
      |> Keyword.get(:namespaces, %{})
      |> Map.get(ns.id, [])
      |> Keyword.get(:ciphers)

    ns
    |> Config.fetch(ciphers: ciphers, source: :config, where: "config :goodbase, GoodBase.Vault")
    |> slot(ns)
  end

  defp dedicated_env(ns) do
    {env, previous} = Namespace.dedicated_env(ns.id)

    env_pair(
      ns,
      {Env, env: env, source: :dedicated_env},
      {Env, env: previous, source: :dedicated_env}
    )
  end

  defp legacy_config(%Namespace{legacy_config: {app, module}} = ns) do
    ciphers = app |> Application.get_env(module, []) |> Keyword.get(:ciphers)

    ns
    |> Config.fetch(
      ciphers: ciphers,
      source: :legacy_config,
      where: "config #{inspect(app)}, #{inspect(module)}"
    )
    |> slot(ns)
  end

  defp legacy_config(_ns), do: {[], []}

  defp legacy_env(%Namespace{legacy_env: {env, previous}} = ns) do
    case EnvCiphers.fetch(env, previous) do
      {:ok, ciphers} ->
        keys =
          for {label, {module, opts}} <- ciphers do
            %Key{
              id: key_id(opts[:key]),
              tag: opts[:tag],
              cipher: {module, opts},
              state: if(label == :default, do: :active, else: :decrypt_only),
              source: :legacy_env
            }
          end

        {keys, []}

      :error ->
        {[], []}
    end
  rescue
    error in RuntimeError -> {[], [problem(ns, error.message)]}
  end

  defp legacy_env(_ns), do: {[], []}

  defp derived(%Namespace{key: :dedicated}), do: {[], []}

  defp derived(ns) do
    env_pair(
      ns,
      {Derived, env: "GOODBASE_VAULT_KEY"},
      {Derived, env: "GOODBASE_VAULT_KEY_PREVIOUS"}
    )
  end

  defp key_source(%Namespace{key_source: {module, opts}} = ns) when is_atom(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :fetch, 2) do
      ns |> module.fetch(opts) |> custom_keys(ns, module)
    else
      {[], [problem(ns, "key source #{inspect(module)} must export fetch/2")]}
    end
  end

  defp key_source(%Namespace{key_source: nil}), do: {[], []}

  defp key_source(ns), do: {[], [problem(ns, "key_source must be {module, opts}")]}

  defp custom_keys({:ok, keys}, ns, module) when is_list(keys) do
    if Enum.all?(keys, &valid_key?/1) do
      {keys, []}
    else
      {[],
       [
         problem(
           ns,
           "key source #{inspect(module)} returned a key that is not a GoodBase.Vault.Key " <>
             "whose cipher exports encrypt/2, decrypt/2 and can_decrypt?/2"
         )
       ]}
    end
  end

  defp custom_keys(:unset, _ns, _module), do: {[], []}

  defp custom_keys({:error, message}, ns, module) when is_binary(message),
    do: {[], [problem(ns, "key source #{inspect(module)}: #{message}")]}

  defp custom_keys(_other, ns, module),
    do: {[], [problem(ns, "key source #{inspect(module)} returned an invalid result")]}

  defp valid_key?(%Key{tag: tag, cipher: {module, opts}})
       when is_binary(tag) and is_atom(module) and is_list(opts),
       do: cipher?(module)

  defp valid_key?(_key), do: false

  defp env_pair(ns, {module, opts}, {previous_module, previous_opts}) do
    case module.fetch(ns, opts) do
      :unset ->
        {[], []}

      current ->
        {keys, problems} = slot(current, ns)

        {previous_keys, previous_problems} =
          ns
          |> previous_module.fetch(Keyword.put(previous_opts, :state, :decrypt_only))
          |> slot(ns)

        {keys ++ previous_keys, problems ++ previous_problems}
    end
  end

  defp slot({:ok, keys}, _ns), do: {keys, []}
  defp slot(:unset, _ns), do: {[], []}
  defp slot({:error, message}, ns), do: {[], [problem(ns, message)]}

  defp assign_states(slots) do
    {keys, _active?} =
      Enum.flat_map_reduce(slots, false, fn
        [], found -> {[], found}
        keys, true -> {Enum.map(keys, &%{&1 | state: :decrypt_only}), true}
        keys, false -> {keep_first_active(keys), true}
      end)

    keys
  end

  defp keep_first_active(keys) do
    {keys, _seen} =
      Enum.map_reduce(keys, false, fn
        %Key{state: :active} = key, false -> {key, true}
        key, seen -> {%{key | state: :decrypt_only}, seen}
      end)

    keys
  end

  defp dedupe(keys, ns) do
    {kept, problems} =
      Enum.reduce(keys, {[], []}, fn key, {kept, problems} ->
        case Enum.find(kept, &(&1.tag == key.tag)) do
          nil -> {[key | kept], problems}
          %Key{cipher: cipher} when cipher == key.cipher -> {kept, problems}
          other -> {kept, [duplicate(ns, other, key) | problems]}
        end
      end)

    {Enum.reverse(kept), Enum.reverse(problems)}
  end

  defp duplicate(ns, first, second) do
    problem(
      ns,
      "two different keys are tagged #{inspect(first.tag)} " <>
        "(from #{inspect(first.source)} and #{inspect(second.source)})"
    )
  end

  defp problem(ns, message), do: "vault namespace #{inspect(ns.id)}: #{message}"
end
