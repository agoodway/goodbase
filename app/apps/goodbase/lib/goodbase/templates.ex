defmodule GoodBase.Templates do
  @moduledoc """
  Multi-kind Liquid template system for the installation, with built-in
  defaults in code and superadmin overrides at `/admin/templates`.

  Every template in the catalog (`GoodBase.Templates.Catalog`) belongs to a
  registered `GoodBase.Templates.Kind` (`"email"`, `"sms"`, `"component"`, or
  a user-registered kind) and declares default Liquid source for each part plus
  a `sample` variable map.

  At runtime, templates render in lax mode so missing variables render empty.
  Parsed `%Solid.Template{}` ASTs are cached alongside overrides in
  `GoodBase.Cache` (TTL from `cache:email_templates_ttl_seconds`, default 5 minutes)
  and invalidated across nodes on save or reset. An overridden part that fails
  to render falls back to its built-in default, records `last_fallback_*` on
  the override row, and emits `[:goodbase, :templates, :render, :exception]`.

  Saving an override renders every part against the template's canonical
  `sample` in strict mode, rejecting unknown variables or filters before they
  can reach users.
  """

  import Ecto.Query

  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.{Audit, Authorization, Hooks}
  alias GoodBase.{Cache, Repo, Settings}
  alias GoodBase.EmailTemplates.Layout
  alias GoodBase.Templates.{Catalog, Liquid, Override, Part, Template}

  @behaviour Hooks.Source

  @impl true
  def hooks do
    for key <- ~w(templates.saved templates.reset) do
      %Hooks.Definition{
        key: key,
        kind: :emit,
        version: 1,
        scope: :account,
        input: %{"key" => :string},
        source: "/templates",
        delivery: [:live, :durable]
      }
    end
  end

  @fallback_event [:goodbase, :templates, :render, :exception]
  @fallback_record_cooldown_seconds 60
  @cache_ttl_setting_key "cache:email_templates_ttl_seconds"

  @doc "The telemetry event emitted when an overridden part falls back to its default."
  @spec fallback_event() :: [atom()]
  def fallback_event, do: @fallback_event

  @doc "Returns `true` when `key` belongs to the templates cache namespace."
  @spec cache_key?(term()) :: boolean()
  def cache_key?({:template_override, _account_id, _key}), do: true
  def cache_key?({:template_override, _key}), do: true
  def cache_key?({:template_default, _key, _part, _hash}), do: true
  def cache_key?({:template_fallback_recorded, _id, _updated_at, _part, _code}), do: true
  def cache_key?(_other), do: false

  @doc """
  Renders template `key` with `variables` (a string-keyed map), using cached
  overrides and parsed Liquid ASTs where valid and falling back to defaults
  otherwise.

  Raises `ArgumentError` if `key` is outside the catalog.

  ## Options

    * `:slot_marker` - raw marker injected as `content` when rendering an
      `:html` component that supports slots.
    * `:raw` - additional raw (unescaped) variables merged after escaping.
  """
  @spec render(String.t(), map(), keyword()) :: map()
  def render(key, variables \\ %{}, opts \\ []) when is_binary(key) and is_map(variables) do
    template = Catalog.fetch!(key)
    kind = Catalog.fetch_kind!(template.kind)
    %{override: override, parsed: parsed_override} = resolved_entry(template, opts[:account_id])

    {parts, fallbacks} = compose(template, kind, override, parsed_override, variables, opts)
    record_fallbacks(override, template.key, template.kind, fallbacks)

    {final_parts, post_fallbacks} = apply_post_render(kind, template, parts, opts)
    record_fallbacks(override, template.key, template.kind, post_fallbacks)

    final_parts
  end

  @doc """
  Convenience helper that renders template `key` and returns the single
  rendered `part` (such as `:body` for SMS or text templates).
  """
  @spec render_part(String.t(), atom(), map(), keyword()) :: term()
  def render_part(key, part, variables \\ %{}, opts \\ [])
      when is_binary(key) and is_atom(part) and is_map(variables) do
    key
    |> render(variables, opts)
    |> Map.fetch!(part)
  end

  defp compose(template, kind, override, parsed_override, variables, opts) do
    Enum.reduce(kind.parts(template), {%{}, []}, fn %Part{} = part, {acc, fallbacks} ->
      case compose_part(template, part, override, parsed_override, variables, opts) do
        {:ok, output} ->
          {Map.put(acc, part.name, output), fallbacks}

        {:fallback, output, code} ->
          {Map.put(acc, part.name, output), fallbacks ++ [{part.name, code}]}
      end
    end)
  end

  defp compose_part(template, %Part{} = part, override, parsed_override, variables, opts) do
    case Override.part(override, part.name) do
      nil ->
        {:ok, render_default_part(template, part, variables, opts)}

      source ->
        parsed = parsed_override && Map.get(parsed_override, to_string(part.name))

        case render_override_part(part, source, parsed, variables, opts) do
          {:ok, output} ->
            {:ok, output}

          {:error, code, _message} ->
            {:fallback, render_default_part(template, part, variables, opts), code}
        end
    end
  end

  defp render_override_part(part, _source, {:ok, %Solid.Template{} = ast}, variables, opts) do
    render_ast(part, ast, variables, opts)
  end

  defp render_override_part(_part, _source, {:error, code, message}, _variables, _opts) do
    {:error, code, message}
  end

  defp render_override_part(part, source, nil, variables, opts) do
    render_source(part, source, variables, opts)
  end

  defp render_default_part(template, %Part{} = part, variables, opts) do
    case Map.get(template.defaults, part.name) do
      nil ->
        nil

      source when is_binary(source) ->
        render_default_source(template, part, source, variables, opts)
    end
  end

  defp render_default_source(template, %Part{} = part, source, variables, opts) do
    with {:ok, ast} <- fetch_default_ast(template.key, part.name, source),
         {:ok, output} <- render_ast(part, ast, variables, opts) do
      output
    else
      {:error, code, _message} ->
        if Keyword.get(opts, :preview, false) and variables != template.sample do
          render_default_source(template, part, source, template.sample, opts)
        else
          raise "the default #{part.name} of template #{template.key} failed (#{code})"
        end
    end
  end

  defp render_source(%Part{} = part, source, variables, opts) do
    liquid_opts = build_liquid_opts(part, opts)

    with {:ok, output} <- Liquid.render(source, variables, liquid_opts) do
      validate_part_output(part, output)
    end
  end

  defp render_ast(%Part{} = part, %Solid.Template{} = ast, variables, opts) do
    liquid_opts = build_liquid_opts(part, opts)

    with {:ok, output} <- Liquid.render_parsed(ast, variables, liquid_opts) do
      validate_part_output(part, output)
    end
  end

  defp build_liquid_opts(%Part{} = part, opts) do
    raw =
      opts
      |> Keyword.get(:raw, %{})
      |> then(fn map ->
        case Keyword.get(opts, :slot_marker) do
          marker when is_binary(marker) -> Map.put(map, "content", marker)
          _ -> map
        end
      end)

    [
      html: part.escape == :html,
      strict: Keyword.get(opts, :strict, false),
      raw: raw
    ]
  end

  defp validate_part_output(%Part{validate: nil}, output), do: {:ok, output}

  defp validate_part_output(%Part{validate: validator}, output) when is_function(validator, 1) do
    validator.(output)
  end

  defp apply_post_render(kind, template, parts, opts) do
    if function_exported?(kind, :post_render, 3) do
      kind.post_render(template, parts, opts)
    else
      {parts, []}
    end
  end

  @doc """
  Emits fallback telemetry events and records the latest fallback metadata on
  `override` when an overridden part falls back to its built-in default.
  """
  @spec record_fallbacks(Override.t() | nil, String.t(), String.t(), [{atom(), atom()}]) :: :ok
  def record_fallbacks(_override, _key, _kind, []), do: :ok

  def record_fallbacks(%Override{} = override, key, kind, fallbacks) do
    for {part, code} <- fallbacks do
      :telemetry.execute(@fallback_event, %{count: 1}, %{
        key: key,
        kind: kind,
        part: part,
        code: code
      })
    end

    {part, code} = List.last(fallbacks)
    throttle_key = {:template_fallback_recorded, override.id, override.updated_at, part, code}

    Cache.read_through(
      throttle_key,
      fn ->
        Repo.update_all(from(o in Override, where: o.id == ^override.id),
          set: [
            last_fallback_at: DateTime.utc_now(:second),
            last_fallback_part: to_string(part),
            last_fallback_code: to_string(code)
          ]
        )

        :recorded
      end,
      ttl: :timer.seconds(@fallback_record_cooldown_seconds)
    )

    :ok
  end

  def record_fallbacks(nil, _key, _kind, _fallbacks), do: :ok

  @doc """
  Lists templates with their overrides (or `nil`), in catalog order, as
  `%{template: template, kind: kind_mod, source: name, override: override}`.

  Pass `kind: "email" | "sms" | "component" | ...` to filter to one kind. When
  unfiltered (`kind: nil`), orphaned overrides whose key left the catalog are
  appended at the end with `template: nil`.
  """
  @spec list(keyword()) :: [
          %{
            template: Template.t() | nil,
            kind: module() | nil,
            source: String.t() | nil,
            override: Override.t() | nil
          }
        ]
  def list(opts \\ []) do
    kind_filter = Keyword.get(opts, :kind)

    overrides =
      Repo.all(from o in Override, where: is_nil(o.account_id), order_by: o.key)
      |> Map.new(&{&1.key, &1})

    listed =
      for {source, templates} <- Catalog.grouped(kind: kind_filter), template <- templates do
        %{
          template: template,
          kind: Catalog.fetch_kind!(template.kind),
          source: source.name(),
          override: overrides[template.key]
        }
      end

    if is_nil(kind_filter) do
      known = MapSet.new(Catalog.all(), & &1.key)

      orphans =
        for {key, override} <- overrides,
            key != Layout.key() and not MapSet.member?(known, key) do
          %{template: nil, kind: nil, source: nil, override: override}
        end

      listed ++ Enum.sort_by(orphans, & &1.override.key)
    else
      listed
    end
  end

  @doc "The template with `key` and its override, or `{:error, :not_found}`."
  @spec get(term()) :: {:ok, Template.t(), Override.t() | nil} | {:error, :not_found}
  def get(key) do
    case Catalog.fetch(key) do
      {:ok, template} -> {:ok, template, global_override(template.key)}
      :error -> {:error, :not_found}
    end
  end

  @doc """
  The source an editor starts from for each part: the override's where it has
  one, else the default (`""` for an optional part with no default).
  """
  @spec sources(Template.t(), Override.t() | nil) :: %{atom() => String.t()}
  def sources(%Template{} = template, override) do
    kind = Catalog.fetch_kind!(template.kind)

    Map.new(kind.parts(template), fn %Part{name: name} ->
      {name, Override.part(override, name) || Map.get(template.defaults, name) || ""}
    end)
  end

  @doc """
  Builds a changeset for `template`'s override from `attrs` (keyed by part
  string or atom names).

  A part left blank or equal to its default (ignoring CRLF and surrounding
  whitespace) is omitted from `parts` so it follows the default. Every other
  part is checked against `part.max_length` and rendered against
  `template.sample` in strict mode.
  """
  @spec change(Template.t(), Override.t() | nil, map()) :: Ecto.Changeset.t()
  def change(%Template{} = template, override, attrs \\ %{}) when is_map(attrs) do
    kind = Catalog.fetch_kind!(template.kind)
    parts_spec = kind.parts(template)

    {normalized_parts, changeset} =
      Enum.reduce(
        parts_spec,
        {%{}, Override.changeset(override || %Override{key: template.key}, %{})},
        fn %Part{} = part, {parts_acc, cs} ->
          apply_part_attr(parts_acc, cs, template, override, part, fetch_attr(attrs, part.name))
        end
      )

    Ecto.Changeset.put_change(changeset, :parts, normalized_parts)
  end

  defp apply_part_attr(parts_acc, cs, template, override, %Part{} = part, :missing) do
    case Override.part(override, part.name) do
      nil -> {parts_acc, cs}
      existing -> validate_and_store_part(parts_acc, cs, template, part, existing)
    end
  end

  defp apply_part_attr(parts_acc, cs, _template, _override, %Part{}, {:ok, nil}) do
    {parts_acc, cs}
  end

  defp apply_part_attr(parts_acc, cs, template, _override, %Part{} = part, {:ok, raw_value})
       when is_binary(raw_value) do
    default = Map.get(template.defaults, part.name) || ""

    if String.trim(raw_value) == "" or same_source?(raw_value, default) do
      {parts_acc, cs}
    else
      validate_and_store_part(parts_acc, cs, template, part, raw_value)
    end
  end

  defp apply_part_attr(parts_acc, cs, _template, _override, %Part{} = part, {:ok, _other}) do
    {parts_acc, Ecto.Changeset.add_error(cs, part.name, "is invalid")}
  end

  defp fetch_attr(attrs, part_name) do
    string_key = to_string(part_name)

    cond do
      Map.has_key?(attrs, string_key) -> {:ok, Map.get(attrs, string_key)}
      Map.has_key?(attrs, part_name) -> {:ok, Map.get(attrs, part_name)}
      true -> :missing
    end
  end

  defp validate_and_store_part(parts_acc, changeset, template, %Part{} = part, source) do
    parts_acc = Map.put(parts_acc, to_string(part.name), source)

    if String.length(source) > part.max_length do
      cs =
        Ecto.Changeset.add_error(
          changeset,
          part.name,
          "should be at most %{count} character(s)",
          count: part.max_length,
          validation: :length,
          kind: :max,
          type: :string
        )

      {parts_acc, cs}
    else
      case render_source(part, source, template.sample, strict: true) do
        {:ok, _output} ->
          {parts_acc, changeset}

        {:error, _code, message} ->
          {parts_acc, Ecto.Changeset.add_error(changeset, part.name, message)}
      end
    end
  end

  @doc """
  Returns `true` when `a` and `b` represent the same Liquid source after
  normalizing CRLF line endings and surrounding whitespace.
  """
  @spec same_source?(String.t(), String.t()) :: boolean()
  def same_source?(a, b), do: normalize_source(a) == normalize_source(b)

  defp normalize_source(text), do: text |> String.replace("\r\n", "\n") |> String.trim()

  @doc """
  Saves the override of the template with `key` from `attrs`, as `user`.
  An override left with no overridden parts is deleted, returning `{:ok, nil}`.
  """
  @spec save(String.t(), map(), User.t() | Scope.t(), keyword()) ::
          {:ok, Override.t() | nil} | {:error, term()}
  def save(key, attrs, actor, opts \\ []) do
    mutate(key, actor, opts[:account_id], fn scope, account_id ->
      case Catalog.fetch(key) do
        :error -> {:error, :not_found}
        {:ok, template} -> save_parts(template, attrs, scope, account_id)
      end
    end)
  end

  defp save_parts(template, attrs, scope, account_id) do
    key = template.key
    override = Repo.one(override_query(key, account_id))

    changeset =
      change(template, override, attrs) |> Ecto.Changeset.put_change(:account_id, account_id)

    cond do
      not changeset.valid? ->
        {:error, %{changeset | action: :validate}}

      Ecto.Changeset.get_field(changeset, :parts) in [nil, %{}] ->
        delete_override(key, account_id, scope)

      true ->
        write_override(changeset, scope)
    end
  end

  @doc "Persists a validated global override for a superadmin."
  @spec persist(Ecto.Changeset.t(), User.t()) :: {:ok, Override.t()} | {:error, term()}
  def persist(changeset, %User{} = user) do
    if is_nil(changeset.data.account_id) and
         is_nil(Ecto.Changeset.get_field(changeset, :account_id)) do
      mutate(changeset.data.key, user, nil, fn scope, _ -> write_override(changeset, scope) end)
    else
      {:error, :unauthorized}
    end
  end

  defp write_override(changeset, scope) do
    changeset
    |> Ecto.Changeset.put_change(:updated_by_id, scope.user.id)
    |> Ecto.Changeset.put_change(:last_fallback_at, nil)
    |> Ecto.Changeset.put_change(:last_fallback_part, nil)
    |> Ecto.Changeset.put_change(:last_fallback_code, nil)
    |> Repo.insert_or_update(force: true)
    |> case do
      {:ok, override} ->
        with :ok <- changed(scope, override.key, override.account_id, :saved), do: {:ok, override}

      error ->
        error
    end
  end

  @doc "Resets a global override from trusted application code."
  @spec reset(String.t()) :: :ok
  def reset(key) when is_binary(key) do
    {:ok, nil} = Repo.transact(fn -> delete_override(key, nil, {:system, "templates"}) end)
    :ok
  end

  @doc "Resets the override for this actor and account."
  @spec reset(String.t(), Scope.t() | User.t(), keyword()) :: :ok | {:error, term()}
  def reset(key, actor, opts \\ []) do
    with {:ok, _} <-
           mutate(key, actor, opts[:account_id], fn scope, id ->
             delete_override(key, id, scope)
           end),
         do: :ok
  end

  defp delete_override(key, id, scope) do
    case Repo.delete_all(override_query(key, id)) do
      {0, _} -> {:ok, nil}
      _ -> with :ok <- changed(scope, key, id, :reset), do: {:ok, nil}
    end
  end

  defp mutate(key, %User{} = user, id, fun), do: mutate(key, Scope.for_user(user), id, fun)

  defp mutate(_key, %Scope{user: %User{id: id}} = scope, nil, fun) do
    Repo.transact(fn ->
      if Scope.superadmin?(scope) and
           Repo.exists?(from u in User, where: u.id == ^id and u.superadmin, lock: "FOR SHARE") do
        fun.(%{scope | account: nil}, nil)
      else
        {:error, :unauthorized}
      end
    end)
  end

  defp mutate(key, %Scope{account: %{id: id}} = scope, id, fun) when is_binary(id) do
    if match?({:ok, %Template{account_scoped: true}}, Catalog.fetch(key)) do
      Authorization.permission_transaction(scope, "account:manage", fn _ -> fun.(scope, id) end)
    else
      {:error, :unauthorized}
    end
  end

  defp mutate(_, _, _, _), do: {:error, :unauthorized}

  defp changed(actor, key, id, event) do
    action = if event == :saved, do: "template.updated", else: "template.reset"
    Audit.log(actor, action, {"template", key}, metadata: %{"account_id" => id})

    Repo.after_commit(fn ->
      Cache.delete!(override_cache_key(key, id))
      :telemetry.execute([:goodbase, :templates, event], %{count: 1}, %{key: key, account_id: id})
    end)

    if id do
      Hooks.emit(Hooks.Context.account!(actor), "templates.#{event}", %{"key" => key})
    else
      :ok
    end
  end

  @doc false
  @spec global_override(String.t()) :: Override.t() | nil
  def global_override(key), do: Repo.one(override_query(key, nil))

  defp override_query(key, nil),
    do: from(o in Override, where: is_nil(o.account_id) and o.key == ^key)

  defp override_query(key, id),
    do: from(o in Override, where: o.account_id == ^id and o.key == ^key)

  @doc """
  Renders `template` with `sample` (defaults to `template.sample`), using the
  valid parts of `changeset` (from `change/3`) and built-in defaults for any
  parts with errors.
  """
  @spec preview(Template.t(), Ecto.Changeset.t(), map() | nil, keyword()) :: map()
  def preview(%Template{} = template, %Ecto.Changeset{} = changeset, sample \\ nil, opts \\ []) do
    kind = Catalog.fetch_kind!(template.kind)
    variables = sample || template.sample
    candidate = valid_candidate(changeset)
    preview_opts = [{:preview, true} | opts]

    {parts, _fallbacks} = compose(template, kind, candidate, nil, variables, preview_opts)

    {final_parts, _post_fallbacks} =
      apply_post_render(kind, template, parts, preview_opts)

    final_parts
  end

  defp valid_candidate(changeset) do
    invalid = changeset.errors |> Keyword.keys() |> Enum.map(&to_string/1)
    candidate = Ecto.Changeset.apply_changes(changeset)
    %{candidate | parts: Map.drop(candidate.parts || %{}, invalid)}
  end

  @doc """
  Runs the template kind's configured `test_action` (if any) with the preview
  rendered using `sample` (or `template.sample`).
  """
  @spec send_test(Template.t(), Ecto.Changeset.t(), User.t(), map() | nil) ::
          {:ok, String.t()} | {:error, String.t()}
  def send_test(
        %Template{} = template,
        %Ecto.Changeset{} = changeset,
        %User{} = user,
        sample \\ nil
      ) do
    kind = Catalog.fetch_kind!(template.kind)

    case function_exported?(kind, :test_action, 0) && kind.test_action() do
      %{run: run} when is_function(run, 3) ->
        rendered = preview(template, changeset, sample)
        run.(template, rendered, user)

      _ ->
        {:error, "No test action is configured for this template kind."}
    end
  end

  @doc """
  Fetches the cached override row and pre-parsed `%Solid.Template{}` ASTs for
  `key`, reading through `GoodBase.Cache` according to
  `cache:email_templates_ttl_seconds`.
  """
  @spec fetch_override_entry(String.t()) :: %{override: Override.t() | nil, parsed: map()}
  def fetch_override_entry(key) when is_binary(key), do: fetch_override_entry(key, nil)

  defp resolved_entry(%Template{account_scoped: true, key: key}, id) when is_binary(id) do
    global = fetch_override_entry(key)
    local = fetch_override_entry(key, id)

    if local.override && global.override do
      %{
        override: %{
          local.override
          | parts: Map.merge(global.override.parts, local.override.parts)
        },
        parsed: Map.merge(global.parsed, local.parsed)
      }
    else
      if local.override, do: local, else: global
    end
  end

  defp resolved_entry(template, _), do: fetch_override_entry(template.key)

  defp fetch_override_entry(key, id) do
    case cache_ttl_seconds() do
      seconds when is_integer(seconds) and seconds > 0 ->
        Cache.read_through(
          override_cache_key(key, id),
          fn -> load_override_entry(key, id) end,
          ttl: :timer.seconds(seconds)
        )

      _zero ->
        load_override_entry(key, id)
    end
  end

  defp load_override_entry(key, id) do
    case Repo.one(override_query(key, id)) do
      nil ->
        %{override: nil, parsed: %{}}

      %Override{parts: parts} = override ->
        parsed =
          Map.new(parts || %{}, fn {part_str, source} ->
            {part_str, if(is_binary(source), do: Liquid.parse(source))}
          end)

        %{override: override, parsed: parsed}
    end
  end

  @doc """
  Fetches or parses the `%Solid.Template{}` AST for a built-in default `source`,
  caching it by `{key, part_name, phash2(source)}`.
  """
  @spec fetch_default_ast(String.t(), atom(), String.t()) ::
          {:ok, Solid.Template.t()} | {:error, :invalid, String.t()}
  def fetch_default_ast(key, part_name, source)
      when is_binary(key) and is_atom(part_name) and is_binary(source) do
    case cache_ttl_seconds() do
      seconds when is_integer(seconds) and seconds > 0 ->
        Cache.read_through(
          default_cache_key(key, part_name, source),
          fn -> Liquid.parse(source) end,
          ttl: :timer.seconds(seconds)
        )

      _zero ->
        Liquid.parse(source)
    end
  end

  defp cache_ttl_seconds do
    setting = Settings.Catalog.fetch!(@cache_ttl_setting_key)

    case Settings.origin(setting) do
      :default -> legacy_cache_ttl_seconds(setting)
      _other -> Settings.value(setting)
    end
  end

  defp legacy_cache_ttl_seconds(setting) do
    with config when is_list(config) <-
           Application.get_env(:goodbase, GoodBase.EmailTemplates, []),
         {:ok, raw} <- Keyword.fetch(config, :cache_ttl_seconds),
         {:ok, value} <- Settings.Setting.cast(setting, raw) do
      value
    else
      _ -> Settings.value(setting)
    end
  end

  @doc "Evicts the cached override entry for `key` across all cluster nodes."
  @spec evict(String.t()) :: :ok
  def evict(key) when is_binary(key) do
    Cache.delete!(override_cache_key(key))
    :ok
  end

  @doc "Returns the `GoodBase.Cache` key for template override `key`."
  @spec override_cache_key(String.t()) :: {:template_override, String.t()}
  def override_cache_key(key), do: {:template_override, key}

  defp override_cache_key(key, nil), do: override_cache_key(key)
  defp override_cache_key(key, id), do: {:template_override, id, key}

  defp default_cache_key(key, part_name, source),
    do: {:template_default, key, part_name, :erlang.phash2(source)}
end
