defmodule GoodBase.Plugins.Manifest do
  @moduledoc "Closed v1 wire format and installed application checks."
  alias GoodBase.Hooks.{Handler, Schema}
  alias GoodBase.Plugins.{Bridge, NoServices, Registration}

  @kinds %{
    "live" => {:emit, :live},
    "durable" => {:emit, :durable},
    "resolve" => {:resolve, :override},
    "action" => {:action, :sync},
    "filter" => {:filter, :sync},
    "contribute" => {:contribute, :sync},
    "check" => {:check, :sync}
  }

  @doc "Raises with a field path, keeping callback values out of diagnostics."
  def validate!(condition, path) do
    unless condition, do: raise(ArgumentError, "invalid plugin #{path}")
  end

  @doc "Loads only explicitly approved code, without starting the package."
  def load!(r) do
    validate!(is_non_struct_map(r) and qualified?(r[:id]), "record.id")
    id = r.id

    r =
      Map.merge(
        %{
          adapter: NoServices,
          allowed_kinds: [],
          registration_policies: %{},
          lifecycle_limits: %{},
          placements: %{},
          mounts: %{},
          sockets: []
        },
        r
      )

    validate!(
      Schema.proper_list?(r.allowed_kinds) and r.allowed_kinds -- Registration.kinds() == [],
      "#{id}.allowed_kinds"
    )

    keys = [
      :allowed_kinds,
      :id,
      :app,
      :entry,
      :adapter,
      :grants,
      :registration_policies,
      :lifecycle_limits,
      :placements,
      :mounts,
      :sockets
    ]

    validate!(
      Enum.sort(Map.keys(Map.delete(r, :activation))) in [
        Enum.sort(keys),
        Enum.sort(keys ++ [:migration, :owner])
      ],
      "#{id}.record"
    )

    validate_host_config!(id, r)

    activation = Map.get(r, :activation)
    validate!(activation in [:installation, :account, :managed], "#{id}.activation")
    application!(r)
    exports!(r, r.entry, manifest: 0, handle: 4)

    validate!(
      is_atom(r.adapter) and Code.ensure_loaded?(r.adapter) and
        function_exported?(r.adapter, :services, 0) and function_exported?(r.adapter, :call, 4),
      "#{id}.adapter"
    )

    ext =
      if function_exported?(r.adapter, :extensions, 0),
        do: callback!(id, :extensions, fn -> r.adapter.extensions() end),
        else: %{}

    validate!(
      is_non_struct_map(ext) and
        Map.keys(ext) --
          [:sources, :settings, :secret_slots, :workers, :choices, :surfaces, :inbound_webhooks] ==
          [],
      "#{id}.extensions"
    )

    version =
      if function_exported?(r.adapter, :contract_version, 0),
        do: callback!(id, :contract_version, fn -> r.adapter.contract_version() end),
        else: 1

    validate!(Schema.positive?(version), "#{id}.contract_version")
    validate!(Schema.proper_list?(Map.get(ext, :sources, [])), "#{id}.sources")
    Map.merge(r, %{activation: activation, extensions: ext, callback_version: version})
  end

  defp validate_host_config!(id, r) do
    validate_policies!(id, r.registration_policies)
    validate_limits!(id, r.lifecycle_limits)
    validate_placements!(id, r.placements)
    validate_mounts!(id, r.mounts)
    validate_sockets!(id, r.sockets)
  end

  defp validate_policies!(id, policies) do
    kinds = Registration.kinds()

    validate!(
      is_non_struct_map(policies) and Enum.all?(policies, &valid_policy?(&1, kinds)),
      "#{id}.registration_policies"
    )
  end

  defp valid_policy?({{kind, key, _policy}, actions}, kinds) do
    kind in kinds and is_binary(key) and is_non_struct_map(actions) and map_size(actions) > 0
  end

  defp valid_policy?(_, _), do: false

  defp validate_limits!(id, limits) do
    validate!(
      is_non_struct_map(limits) and
        Enum.all?(limits, fn {k, v} -> is_binary(k) and is_integer(v) and v > 0 end),
      "#{id}.lifecycle_limits"
    )
  end

  defp validate_placements!(id, placements) do
    validate!(
      is_non_struct_map(placements) and
        Enum.all?(placements, fn {k, v} -> is_binary(k) and v in [:core, :web] end),
      "#{id}.placements"
    )
  end

  defp validate_mounts!(id, mounts) do
    validate!(
      is_non_struct_map(mounts) and Enum.all?(mounts, &valid_mount?/1),
      "#{id}.mounts"
    )
  end

  defp valid_mount?({key, path}) when is_binary(key) and is_binary(path), do: true

  defp valid_mount?({key, {app, setting, default}})
       when is_binary(key) and is_atom(app) and is_atom(setting) and is_binary(default),
       do: true

  defp valid_mount?(_), do: false

  defp validate_sockets!(id, sockets) do
    validate!(
      Schema.proper_list?(sockets) and Enum.all?(sockets, &valid_socket?/1),
      "#{id}.sockets"
    )

    unique!(Enum.map(sockets, &elem(&1, 0)), "#{id}.sockets")
  end

  defp valid_socket?({key, path, module, profile}) do
    is_binary(key) and is_binary(path) and is_atom(module) and
      module not in [nil, true, false] and profile in [:guest, :member]
  end

  defp valid_socket?(_), do: false

  @doc "Validates OTP library metadata."
  def application!(r) do
    validate!(
      is_atom(r.app) and Application.ensure_loaded(r.app) == :ok and
        Application.spec(r.app, :mod) == [],
      "#{r.id}.app"
    )
  end

  defp exports!(r, m, exports) do
    validate!(
      m in Application.spec(r.app, :modules) and Code.ensure_loaded?(m) and
        Enum.all?(exports, fn {f, a} -> function_exported?(m, f, a) end),
      "#{r.id}.module exports"
    )
  end

  defp callback!(id, field, fun) do
    fun.()
  catch
    _, _ -> raise ArgumentError, "#{id}.#{field} callback failed"
  end

  @doc "Validates manifest metadata and native declarations before indexing hook sources."
  def prepare!(%{id: id} = r) do
    m = callback!(id, :manifest, fn -> r.entry.manifest() end)
    exact!(m, ~w(format id version host_api requires services handlers schema), "#{id}.manifest")
    validate!(m["format"] === 1 and m["id"] == id, "#{id}.format/id")
    v = m["version"]

    validate!(
      is_binary(v) and match?({:ok, _}, Version.parse(v)) and
        v == to_string(Application.spec(r.app, :vsn)),
      "#{id}.version"
    )

    compatible!("1.0.0", m["host_api"], "#{id}.host_api")
    services!(r, m)

    validate!(
      Schema.proper_list?(m["requires"]) and Schema.proper_list?(m["handlers"]),
      "#{id}.requires/handlers"
    )

    for dep <- m["requires"] do
      exact!(dep, ~w(id version), "#{id}.requires")
      validate!(qualified?(dep["id"]) and dep["id"] != id, "#{id}.requires self or invalid id")
    end

    unique!(Enum.map(m["requires"], & &1["id"]), "#{id}.requires")
    schema = schema!(r, m["schema"])

    declarations =
      if function_exported?(r.entry, :registrations, 0),
        do: callback!(id, :registrations, fn -> r.entry.registrations() end),
        else: []

    validate!(
      Schema.proper_list?(declarations) and Enum.all?(declarations, &is_non_struct_map/1),
      "#{id}.registrations"
    )

    r
    |> Map.merge(%{manifest: m, version: v, schema: schema, registrations: declarations})
    |> Registration.prepare!()
  end

  @doc "Binds handlers against the combined host and package source index."
  def resolve!(%{id: id, manifest: m} = r, defs) do
    handlers = Enum.map(m["handlers"], &handler!(id, &1, defs))
    unique!(Enum.map(handlers, & &1.id), "#{id}.handlers")
    Map.put(r, :handlers, handlers)
  end

  defp services!(%{id: id} = r, m) do
    available = callback!(id, :services, fn -> r.adapter.services() end)

    for ids <- [available, r.grants, m["services"]] do
      validate!(
        Schema.proper_list?(ids) and Enum.all?(ids, &Schema.id?/1) and ids == Enum.uniq(ids),
        "#{id}.services"
      )
    end

    validate!(
      Enum.sort(r.grants) == Enum.sort(m["services"]) and r.grants -- available == [],
      "#{id}.grants"
    )
  end

  @doc "Checks provider or host SemVer compatibility."
  def compatible!(v, req, path) do
    validate!(
      is_binary(req) and match?({:ok, _}, Version.parse_requirement(req)) and
        Version.match?(v, req),
      path
    )
  end

  @doc "Checks unique identities."
  def unique!(values, path), do: validate!(Enum.uniq(values) == values, "duplicate #{path}")

  @doc "Checks the stable package namespace."
  def qualified?(s), do: Schema.key?(s) and not String.contains?(s, "-")

  defp exact!(map, keys, path),
    do: validate!(is_non_struct_map(map) and Enum.sort(Map.keys(map)) == Enum.sort(keys), path)

  defp handler!(id, h, defs) do
    path = "#{id}.handlers"

    validate!(
      is_non_struct_map(h) and Schema.id?(h["id"]) and
        Regex.match?(~r/\A[a-z][a-z0-9_]*\z/, h["id"]),
      path
    )

    path = path <> "." <> h["id"]
    d = defs[h["key"]]

    validate!(
      not is_nil(d) and :plugin in d.consumers and h["contract"] === d.version and
        Map.has_key?(@kinds, h["kind"]),
      "#{path}.key/contract/kind"
    )

    {kind, mode} = @kinds[h["kind"]]
    validate!(kind == d.kind and (kind != :emit or mode in d.delivery), "#{path}.mode")
    priority = options!(h, kind, mode, path, d)

    %Handler{
      id: h["id"],
      key: d.key,
      owner: {:plugin, id},
      version: d.version,
      kind: kind,
      mode: mode,
      priority: priority,
      callback: Bridge
    }
  end

  defp options!(h, kind, mode, path, d) do
    optional = if mode == :sync, do: ["priority"], else: []
    fields = if kind == :filter, do: ["fields"], else: []
    exact!(Map.drop(h, optional), ~w(id key kind contract) ++ fields, path)
    priority = Map.get(h, "priority", 100)

    validate!(
      is_integer(priority) and (kind != :filter or Schema.subset?(h["fields"], d.writable)),
      "#{path}.priority/fields"
    )

    priority
  end

  @doc "Validates the pinned migration identity including retained packages."
  def schema!(r, nil) when not is_map_key(r, :migration), do: nil

  def schema!(r, s) do
    exact!(s, ~w(prefix target), "#{r.id}.schema")
    p = s["prefix"]
    t = s["target"]

    validate!(
      is_binary(p) and Regex.match?(~r/\A[a-z][a-z0-9_]{0,62}\z/, p) and
        not String.starts_with?(p, ["pg_", "goodbase"]) and
        p not in ~w(public information_schema pgflow auth storage extensions durex good_analytics tango),
      "#{r.id}.schema.prefix"
    )

    validate!(
      is_atom(r[:owner]) and r[:owner] not in [nil, false, true] and
        r.owner not in Application.fetch_env!(:goodbase, :upstream_apps) and
        Regex.match?(~r/\A[a-z][a-z0-9_]*\z/, Atom.to_string(r.owner)),
      "#{r.id}.owner"
    )

    validate!(
      is_atom(r[:migration]) and
        Regex.match?(~r/\AElixir(?:\.[A-Z][a-zA-Z0-9_]*)+\z/, Atom.to_string(r[:migration])),
      "#{r.id}.migration"
    )

    exports!(r, r[:migration], current_version: 0, up: 1, down: 1)

    validate!(
      t in 1..99 and
        callback!(r.id, :current_version, fn -> r.migration.current_version() end) === t,
      "#{r.id}.schema.target"
    )

    %{prefix: p, target: t, label: hd(Module.split(r.migration))}
  end
end
