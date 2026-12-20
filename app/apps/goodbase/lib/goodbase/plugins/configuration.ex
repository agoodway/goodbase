defmodule GoodBase.Plugins.Configuration do
  @moduledoc "Compiles native plugin declarations into the host activation schema."
  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization
  alias GoodBase.Plugins.{ActivationCatalog, Manifest, Registration, Settings}

  @doc "Checks declarations after Registration validates the closed wire shape."
  @spec validate!(Registration.t()) :: :ok
  def validate!(%Registration{kind: :settings} = row) do
    fields!(row)
    :ok
  end

  def validate!(%Registration{kind: :secret_slots} = row) do
    Manifest.validate!(map_size(row.options.slots) > 0, "#{row.plugin_id}.secret_slots")
    :ok
  end

  def validate!(%Registration{kind: :services, options: %{ids: [_ | _]}}), do: :ok

  @doc "Indexes required slots by local capability without loading credentials."
  @spec slots!(map(), map()) :: {map(), map()}
  def slots!(plugin, fields) do
    slots =
      for row <- plugin.registrations,
          row.kind == :secret_slots,
          pair <- row.options.slots,
          do: pair

    path = "#{plugin.id}.secret_slots"
    Manifest.unique!(Enum.map(slots, &elem(&1, 0)), path)

    pairs =
      for {key, ids} <- slots, id <- ids do
        Manifest.validate!(id in plugin.capabilities and not Map.has_key?(fields, key), path)
        {id, key}
      end

    {Map.new(slots, fn {key, _} -> {key, true} end),
     Enum.group_by(Enum.sort(pairs), &elem(&1, 0), &elem(&1, 1))}
  end

  @doc """
  Lists safe labels and opaque versions for a manager. The trusted secrets
  provider may implement choices(account_id, plugin_id, slot) returning
  {:ok, [{label, version}]}. Missing or invalid choices disable selection.
  The provider must still verify each selected version through fetch/5.
  """
  @spec choices(Scope.t(), String.t(), String.t()) :: [{String.t(), String.t()}] | nil
  def choices(%Scope{execution: nil, impersonator: nil} = scope, id, slot) do
    with {:membership, member} <- Scope.principal(scope),
         {:ok, %{account_user: %{id: ^member}}} <-
           Authorization.authorize(scope, "plugins:manage", %{
             operation: :configure,
             plugin_id: id
           }),
         true <- Map.has_key?(ActivationCatalog.entries()[id].secret_slots, slot),
         provider when not is_nil(provider) <- ActivationCatalog.adapter(:secrets),
         {:ok, list} when is_list(list) <- provider.choices(scope.account.id, id, slot),
         true <- Enum.all?(list, &choice?/1) do
      list
    else
      _ -> nil
    end
  catch
    _, _ -> nil
  end

  def choices(_, _, _), do: nil

  defp choice?({label, version}) when is_binary(label) and is_binary(version),
    do: label != "" and version != "" and String.valid?(label) and String.valid?(version)

  defp choice?(_), do: false

  @doc "Returns the single versioned document owned by this plugin."
  @spec schema!(map()) :: {pos_integer(), map()}
  def schema!(plugin) do
    case Enum.filter(plugin.registrations, &(&1.kind == :settings)) do
      [] -> {1, %{}}
      [row] -> {row.options.version, fields!(row)}
      _ -> raise ArgumentError, "#{plugin.id}.settings multiple schemas"
    end
  end

  defp fields!(row) do
    Map.new(row.options.fields, fn {key, raw} ->
      path = "#{row.plugin_id}.settings.#{key}"
      type = %{"integer" => :integer, "boolean" => :boolean, "string" => :string}[raw["type"]]
      required = Map.get(raw, "required", true)
      Manifest.validate!(is_boolean(required), path)

      spec =
        for key <- [:min, :max, :default],
            name = Atom.to_string(key),
            Map.has_key?(raw, name),
            into: %{type: type, required: required},
            do: {key, raw[name]}

      validate_bounds!(spec, path)
      if Map.has_key?(spec, :default), do: Manifest.validate!(Settings.valid_default?(spec), path)
      {key, spec}
    end)
  end

  defp validate_bounds!(spec, path) do
    for {_, n} <- Map.take(spec, [:min, :max]) do
      Manifest.validate!(
        is_integer(n) and (spec.type == :integer or (spec.type == :string and n >= 0)),
        path
      )
    end

    Manifest.validate!(is_nil(spec[:min]) or is_nil(spec[:max]) or spec.min <= spec.max, path)
  end
end
