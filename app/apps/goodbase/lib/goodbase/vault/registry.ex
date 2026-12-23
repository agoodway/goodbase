defmodule GoodBase.Vault.Registry do
  @moduledoc """
  Collects vault namespace declarations from every source and checks them.

  Sources, in order:

    * core's own static list, owned by `{:core, "core"}`;
    * `config :goodbase, :extra_vault_sources, app: Module`, owned by
      `{:app, "app"}`, whose IDs must start with `"app."` (a `nil` or `false`
      entry is dropped);
    * `config :goodbase, GoodBase.Vault, sources: [Module]`, owned by
      `{:user, first_segment}`, whose first segment must not be reserved;
    * `:vault_namespace` plugin registrations, owned by `{:plugin, plugin_id}`,
      whose IDs must start with `"plugin_id."`.

  `namespaces/0` reads every source on each call and reports every problem
  at once. It is also the `:vault_namespace` registration validator.
  """

  alias GoodBase.Plugins
  alias GoodBase.Plugins.{Manifest, Registration}
  alias GoodBase.Vault.Namespace

  @core_sources []
  @goodbase_apps ~w(core webhooks issues runtime support analytics realtime search cdc web goodbase)
  @keys [
    :id,
    :required,
    :key,
    :key_source,
    :reencrypt,
    :check_only
  ]

  @doc "Accepts a `:vault_namespace` registration whose `module` exports `namespaces/0`."
  @spec validate!(Registration.t()) :: :ok
  def validate!(%Registration{kind: :vault_namespace, options: %{module: module}} = row) do
    Manifest.validate!(
      is_atom(module) and Code.ensure_loaded?(module) and
        function_exported?(module, :namespaces, 0),
      "#{row.plugin_id}.vault_namespace.module"
    )

    :ok
  end

  def validate!(%Registration{} = row),
    do: Manifest.validate!(false, "#{row.plugin_id}.#{row.kind}.options")

  @doc """
  Every declared namespace, sorted by ID, or every problem found in the
  declarations.
  """
  @spec namespaces() :: {:ok, [Namespace.t()]} | {:error, [String.t()]}
  def namespaces do
    {sources, source_problems} = sources()
    reserved = reserved(sources)

    {namespaces, problems} =
      Enum.reduce(sources, {[], source_problems}, fn source, {acc, problems} ->
        {found, more} = declarations(source, reserved)
        {acc ++ found, problems ++ more}
      end)

    case problems ++ conflicts(namespaces) do
      [] -> {:ok, namespaces |> Enum.map(&elem(&1, 1)) |> Enum.sort_by(& &1.id)}
      problems -> {:error, problems}
    end
  end

  # A source is {module, owner, prefix}; owner :user is resolved per namespace.
  defp sources do
    core = Enum.map(@core_sources, &{&1, {:core, "core"}, nil})
    {apps, app_problems} = app_sources()
    {users, user_problems} = user_sources()
    {core ++ apps ++ users ++ plugin_sources(), app_problems ++ user_problems}
  end

  defp app_sources do
    case Application.get_env(:goodbase, :extra_vault_sources, []) do
      entries when is_list(entries) ->
        if Keyword.keyword?(entries) do
          {for({app, module} <- entries, module not in [nil, false], do: app_source(app, module)),
           []}
        else
          {[], ["config :goodbase, :extra_vault_sources must be a keyword list"]}
        end

      _ ->
        {[], ["config :goodbase, :extra_vault_sources must be a keyword list"]}
    end
  end

  defp app_source(app, module) do
    name = Atom.to_string(app)
    {module, {:app, name}, name <> "."}
  end

  defp user_sources do
    case Keyword.get(Application.get_env(:goodbase, GoodBase.Vault, []), :sources, []) do
      modules when is_list(modules) -> {Enum.map(modules, &{&1, :user, nil}), []}
      _ -> {[], ["config :goodbase, GoodBase.Vault, sources: must be a list of modules"]}
    end
  end

  defp plugin_sources do
    for row <- Registration.list(Plugins.catalog(), :vault_namespace),
        do: {row.options.module, {:plugin, row.plugin_id}, row.plugin_id <> "."}
  end

  defp reserved(sources) do
    owned =
      for {_, {kind, name}, _} <- sources, kind in [:app, :plugin] do
        name |> String.split(".") |> hd()
      end

    MapSet.new(@goodbase_apps ++ owned)
  end

  defp declarations({module, owner, prefix}, reserved) do
    case call(module) do
      {:ok, specs} ->
        specs
        |> Enum.map(&build(module, owner, prefix, reserved, &1))
        |> Enum.reduce({[], []}, fn
          {:ok, namespace}, {ok, problems} -> {ok ++ [{module, namespace}], problems}
          {:error, more}, {ok, problems} -> {ok, problems ++ more}
        end)

      {:error, problem} ->
        {[], ["#{inspect(module)}: #{problem}"]}
    end
  end

  defp call(module) do
    if is_atom(module) and Code.ensure_loaded?(module) and
         function_exported?(module, :namespaces, 0) do
      case module.namespaces() do
        specs when is_list(specs) -> {:ok, specs}
        _ -> {:error, "namespaces/0 must return a list of declarations"}
      end
    else
      {:error, "is not a vault source: it must export namespaces/0"}
    end
  rescue
    exception -> {:error, "namespaces/0 raised #{inspect(exception.__struct__)}"}
  catch
    kind, _ -> {:error, "namespaces/0 failed with #{kind}"}
  end

  defp build(module, owner, prefix, reserved, spec) do
    if Keyword.keyword?(spec) and Namespace.valid_id?(spec[:id]) do
      id = spec[:id]
      owner = owner(owner, id)

      problems =
        keys_problems(spec) ++
          owner_problems(owner, prefix, id, reserved) ++ value_problems(spec)

      if problems == [] do
        {:ok, struct!(Namespace, [{:owner, owner} | spec])}
      else
        {:error, Enum.map(problems, &"#{inspect(module)}: namespace #{inspect(id)} #{&1}")}
      end
    else
      {:error, ["#{inspect(module)}: a declaration has no valid :id"]}
    end
  end

  defp owner(:user, id), do: {:user, id |> String.split(".") |> hd()}
  defp owner(owner, _), do: owner

  defp keys_problems(spec) do
    keys = Keyword.keys(spec)

    Enum.map(Enum.uniq(keys) -- @keys, &"has unknown key #{inspect(&1)}") ++
      Enum.map(Enum.uniq(keys -- Enum.uniq(keys)), &"repeats key #{inspect(&1)}")
  end

  defp owner_problems({:user, segment}, _, _, reserved) do
    if MapSet.member?(reserved, segment),
      do: ["uses the reserved first segment #{inspect(segment)}"],
      else: []
  end

  defp owner_problems(_, nil, _, _), do: []

  defp owner_problems(_, prefix, id, _) do
    if String.starts_with?(id, prefix), do: [], else: ["must start with #{inspect(prefix)}"]
  end

  defp value_problems(spec) do
    for {key, value} <- spec, key in @keys, key != :id, not valid?(key, value) do
      "has an invalid #{inspect(key)}"
    end
  end

  defp valid?(:required, value) when value in [:always, :never], do: true

  defp valid?(:required, {module, fun}) when is_atom(module) and is_atom(fun),
    do: Code.ensure_loaded?(module) and function_exported?(module, fun, 0)

  defp valid?(:key, value), do: value in [:derived, :dedicated]

  defp valid?(:key_source, {module, opts}), do: name?(module) and Keyword.keyword?(opts)

  defp valid?(:reencrypt, fields) when is_list(fields), do: Enum.all?(fields, &schema_fields?/1)
  defp valid?(:reencrypt, module), do: name?(module)

  defp valid?(:check_only, value), do: is_boolean(value)
  defp valid?(_, _), do: false

  defp schema_fields?({schema, [_ | _] = fields}),
    do: name?(schema) and Enum.all?(fields, &name?/1)

  defp schema_fields?(_), do: false

  defp name?(value), do: is_atom(value) and value not in [nil, true, false]

  defp conflicts(namespaces) do
    duplicates =
      for {id, [_, _ | _] = found} <- Enum.group_by(namespaces, &elem(&1, 1).id) do
        "namespace #{inspect(id)} is declared more than once, by #{modules(found)}"
      end

    # Both variables count: "a.b_previous" names the variable that holds
    # "a.b"'s previous key. Each set of IDs is reported once.
    envs =
      for {env, [_, _ | _] = found} <-
            namespaces
            |> Enum.uniq_by(&elem(&1, 1).id)
            |> Enum.flat_map(fn {_, ns} = entry ->
              ns.id |> Namespace.dedicated_env() |> Tuple.to_list() |> Enum.map(&{&1, entry})
            end)
            |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
            |> Enum.sort() do
        ids = found |> Enum.map(&inspect(elem(&1, 1).id)) |> Enum.sort() |> Enum.join(" and ")
        {ids, "namespaces #{ids} share the key variable #{env}, by #{modules(found)}"}
      end

    Enum.sort(duplicates) ++ (envs |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)))
  end

  defp modules(found),
    do: found |> Enum.map(&inspect(elem(&1, 0))) |> Enum.uniq() |> Enum.join(" and ")
end
