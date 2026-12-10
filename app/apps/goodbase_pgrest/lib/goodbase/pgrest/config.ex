defmodule GoodBase.PgRest.Config do
  @moduledoc """
  Reads, validates, and caches runtime configuration for `:goodbase_pgrest`.

  `refresh!/0` initializes `PgRest.Plug`, `CORSPlug`, and optional rate limiting
  once and caches the result in `:persistent_term` so `GoodBase.PgRestWeb.Plug`
  does no per-request initialization. `clear!/0` erases the cache on shutdown.
  """

  alias GoodBase.Authorization.Rule
  alias GoodBase.PgRest.Authorization
  alias GoodBase.PgRestWeb.{Context, Cors, Error}
  alias GoodBaseWeb.Plugs.RateLimit

  @runtime_key {__MODULE__, :runtime}
  @default_mount_path "/rest/v1"
  @default_registry GoodBase.PgRest.Registry
  @default_repo GoodBase.Repo
  @default_max_limit 1_000
  @default_statement_timeout "10s"

  @allowed_keys [
    :enabled,
    :mount_path,
    :repo,
    :registry,
    :auth,
    :rate_limit_bucket,
    :cors_origins,
    :otp_app,
    :modules,
    :functions,
    :introspect,
    :schemas,
    :function_opts,
    :function_permissions,
    :authorization,
    :context_builder,
    :anonymous?,
    :max_limit,
    :max_embed_depth,
    :max_body_bytes,
    :max_bulk_rows,
    :require_filters_for_mutations,
    :aggregates,
    :plan_enabled,
    :count_modes,
    :tx_end,
    :statement_cache,
    :statement_timeout,
    :extra_search_path,
    :write_settings,
    :hoisted_tx_settings,
    :rls
  ]

  @pgrest_plug_passthrough_keys [
    :max_embed_depth,
    :max_body_bytes,
    :max_bulk_rows,
    :require_filters_for_mutations,
    :aggregates,
    :plan_enabled,
    :count_modes,
    :tx_end,
    :statement_cache,
    :extra_search_path,
    :write_settings,
    :hoisted_tx_settings,
    :rls
  ]

  @type runtime :: %{
          prefix: [String.t()],
          auth: :api_key | :rls | {module(), term()},
          cors_opts: keyword(),
          rate_limit_opts: map() | nil,
          pgrest_opts: map(),
          function_permissions: %{optional(tuple()) => Rule.t()}
        }

  @doc "Whether `:goodbase_pgrest` is enabled (defaults to `false`)."
  @spec enabled?() :: boolean()
  def enabled?, do: Application.get_env(:goodbase_pgrest, :enabled, false) == true

  @doc "Configured mount path (defaults to `\"/rest/v1\"`)."
  @spec mount_path() :: String.t()
  def mount_path, do: Application.get_env(:goodbase_pgrest, :mount_path, @default_mount_path)

  @doc "Configured `PgRest.Registry` name."
  @spec registry() :: atom()
  def registry, do: Application.get_env(:goodbase_pgrest, :registry, @default_registry)

  @doc "Configured Ecto repository (defaults to `GoodBase.Repo`)."
  @spec repo() :: module()
  def repo, do: Application.get_env(:goodbase_pgrest, :repo, @default_repo)

  @doc "Configured authentication mode (`:api_key`, `:rls`, or `{PlugMod, opts}`)."
  @spec auth_mode() :: :api_key | :rls | {module(), term()}
  def auth_mode, do: Application.get_env(:goodbase_pgrest, :auth, :api_key)

  @doc "Configured rate limit bucket atom, or `false` to disable."
  @spec rate_limit_bucket() :: atom() | false
  def rate_limit_bucket, do: Application.get_env(:goodbase_pgrest, :rate_limit_bucket, :api)

  @doc "Configured CORS origins override, or `nil` to inherit `GoodBaseWeb.ApiCors.origins/0`."
  @spec cors_origins() :: [String.t() | Regex.t()] | nil
  def cors_origins, do: Application.get_env(:goodbase_pgrest, :cors_origins)

  @doc "Configured `PgRest.Authorization` module (or `nil` in `:rls` mode unless overridden)."
  @spec authorization_module() :: module() | nil
  def authorization_module do
    default = if auth_mode() == :rls, do: nil, else: Authorization
    Application.get_env(:goodbase_pgrest, :authorization, default)
  end

  @doc "Cached runtime configuration from `:persistent_term`, or `nil` when inactive."
  @spec runtime() :: runtime() | nil
  def runtime, do: :persistent_term.get(@runtime_key, nil)

  @doc "Compiled permission rules for introspected functions."
  @spec function_permissions() :: %{optional(tuple()) => Rule.t()}
  def function_permissions do
    case runtime() do
      %{function_permissions: rules} -> rules
      nil -> parse_function_permissions!(raw_env())
    end
  end

  @doc """
  Validates all `:goodbase_pgrest` options and loads `:otp_app` if configured.

  Raises `ArgumentError` on unknown keys or invalid option values.
  """
  @spec validate!() :: :ok
  def validate! do
    env = raw_env()
    validate_keys!(env)
    _ = mount_segments!(Keyword.get(env, :mount_path, @default_mount_path))
    validate_auth!(Keyword.get(env, :auth, :api_key), env)
    validate_rate_limit_bucket!(Keyword.get(env, :rate_limit_bucket, :api))
    validate_sources!(env)
    _ = parse_function_permissions!(env)
    _ = registry_opts(env)
    _ = env |> pgrest_plug_opts() |> PgRest.Plug.init()
    :ok
  end

  @doc """
  Builds the validated keyword options passed to `PgRest.Registry.start_link/1`.
  """
  @spec registry_opts() :: keyword()
  def registry_opts, do: registry_opts(raw_env())

  @doc """
  Builds the keyword options passed to `PgRest.Plug.init/1`.
  """
  @spec pgrest_plug_opts() :: keyword()
  def pgrest_plug_opts, do: pgrest_plug_opts(raw_env())

  @doc """
  Initializes `PgRest.Plug`, `CORSPlug`, and `RateLimit` options and caches them
  in `:persistent_term`.
  """
  @spec refresh!() :: runtime()
  def refresh! do
    env = raw_env()
    prefix = mount_segments!(Keyword.get(env, :mount_path, @default_mount_path))
    auth = init_auth(Keyword.get(env, :auth, :api_key))
    cors_opts = CORSPlug.init(Cors.options())
    rate_limit_opts = init_rate_limit_opts(Keyword.get(env, :rate_limit_bucket, :api))
    pgrest_opts = env |> pgrest_plug_opts() |> PgRest.Plug.init()
    fn_permissions = parse_function_permissions!(env)

    runtime = %{
      prefix: prefix,
      auth: auth,
      cors_opts: cors_opts,
      rate_limit_opts: rate_limit_opts,
      pgrest_opts: pgrest_opts,
      function_permissions: fn_permissions
    }

    :persistent_term.put(@runtime_key, runtime)
    runtime
  end

  @doc "Erases the cached `:persistent_term` runtime configuration."
  @spec clear!() :: :ok
  def clear! do
    :persistent_term.erase(@runtime_key)
    :ok
  end

  @doc """
  Returns all resource modules configured via `:modules` or discovered from `:otp_app`.
  """
  @spec resource_modules() :: [module()]
  def resource_modules, do: resource_modules(raw_env())

  @doc "Returns configured declared `PgRest.Function` modules."
  @spec function_modules() :: [module()]
  def function_modules, do: Application.get_env(:goodbase_pgrest, :functions, [])

  defp raw_env do
    :goodbase_pgrest
    |> Application.get_all_env()
    |> Keyword.delete(:included_applications)
  end

  defp validate_keys!(env) do
    case Keyword.keys(env) -- @allowed_keys do
      [] ->
        :ok

      unknown ->
        raise ArgumentError,
              "unknown :goodbase_pgrest config option(s): #{inspect(unknown)}"
    end
  end

  defp mount_segments!(path) when is_binary(path) do
    case String.split(path, "/", trim: true) do
      [] ->
        raise ArgumentError,
              ":goodbase_pgrest :mount_path must have at least one path segment (cannot be \"/\"), got: #{inspect(path)}"

      segments ->
        segments
    end
  end

  defp mount_segments!(other) do
    raise ArgumentError,
          ":goodbase_pgrest :mount_path must be a string such as \"/rest/v1\", got: #{inspect(other)}"
  end

  defp validate_auth!(:api_key, _env), do: :ok

  defp validate_auth!(:rls, env) do
    case Keyword.get(env, :rls) do
      opts when is_list(opts) and opts != [] ->
        :ok

      _other ->
        raise ArgumentError,
              ":goodbase_pgrest auth: :rls requires a non-empty :rls option list"
    end
  end

  defp validate_auth!({mod, _opts}, _env) when is_atom(mod) and not is_nil(mod) do
    unless Code.ensure_loaded?(mod) and function_exported?(mod, :init, 1) and
             function_exported?(mod, :call, 2) do
      raise ArgumentError,
            ":goodbase_pgrest auth plug #{inspect(mod)} must implement Plug (init/1 and call/2)"
    end

    :ok
  end

  defp validate_auth!(other, _env) do
    raise ArgumentError,
          ":goodbase_pgrest :auth must be :api_key, :rls, or {PlugModule, opts}, got: #{inspect(other)}"
  end

  defp validate_rate_limit_bucket!(false), do: :ok

  defp validate_rate_limit_bucket!(bucket) when is_atom(bucket) and not is_nil(bucket), do: :ok

  defp validate_rate_limit_bucket!(other) do
    raise ArgumentError,
          ":goodbase_pgrest :rate_limit_bucket must be an atom or false, got: #{inspect(other)}"
  end

  defp validate_sources!(env) do
    otp_app = Keyword.get(env, :otp_app)
    modules = Keyword.get(env, :modules)

    cond do
      is_list(modules) ->
        :ok

      is_atom(otp_app) and not is_nil(otp_app) ->
        ensure_otp_app_loaded!(otp_app)

      is_nil(otp_app) and is_nil(modules) ->
        raise ArgumentError,
              ":goodbase_pgrest requires :otp_app or :modules when enabled: true"

      true ->
        raise ArgumentError,
              ":goodbase_pgrest :otp_app must be an atom and :modules a list of modules"
    end
  end

  defp ensure_otp_app_loaded!(otp_app) do
    case Application.load(otp_app) do
      :ok ->
        :ok

      {:error, {:already_loaded, ^otp_app}} ->
        :ok

      {:error, reason} ->
        raise ArgumentError,
              ":goodbase_pgrest could not load :otp_app #{inspect(otp_app)}: #{inspect(reason)}"
    end
  end

  defp resource_modules(env) do
    candidates =
      case Keyword.get(env, :modules) do
        modules when is_list(modules) ->
          modules

        nil ->
          otp_app = Keyword.fetch!(env, :otp_app)
          ensure_otp_app_loaded!(otp_app)
          {:ok, mods} = :application.get_key(otp_app, :modules)
          mods
      end

    Enum.filter(candidates, fn mod ->
      Code.ensure_loaded?(mod) and function_exported?(mod, :__pgrest_resource__, 0) and
        mod.__pgrest_resource__()
    end)
  end

  defp registry_opts(env) do
    base = [name: Keyword.get(env, :registry, @default_registry)]

    base =
      case Keyword.get(env, :modules) do
        modules when is_list(modules) -> Keyword.put(base, :modules, modules)
        nil -> Keyword.put(base, :otp_app, Keyword.fetch!(env, :otp_app))
      end

    base
    |> maybe_put(:schemas, Keyword.get(env, :schemas))
    |> maybe_put(:functions, Keyword.get(env, :functions))
    |> maybe_put(:function_opts, Keyword.get(env, :function_opts))
    |> maybe_put(:introspect, normalize_introspect!(Keyword.get(env, :introspect), env))
  end

  defp normalize_introspect!(nil, _env), do: nil

  defp normalize_introspect!(opts, env) when is_list(opts) do
    auth_mode = Keyword.get(env, :auth, :api_key)
    plug_auth = resolved_authorization(env, auth_mode)
    repo = Keyword.get(env, :repo, @default_repo)
    mode = Keyword.get(opts, :mode, if(auth_mode == :rls, do: :rls, else: :app))

    opts =
      opts
      |> Keyword.put_new(:repo, repo)
      |> Keyword.put_new(:mode, mode)

    if mode == :app do
      put_introspect_authorization!(opts, plug_auth)
    else
      opts
    end
  end

  defp normalize_introspect!(other, _env) do
    raise ArgumentError,
          ":goodbase_pgrest :introspect must be a keyword list or nil, got: #{inspect(other)}"
  end

  defp put_introspect_authorization!(opts, plug_auth) do
    case Keyword.fetch(opts, :authorization) do
      :error when is_nil(plug_auth) ->
        opts

      :error ->
        Keyword.put(opts, :authorization, plug_auth)

      {:ok, ^plug_auth} ->
        opts

      {:ok, other} ->
        raise ArgumentError,
              ":goodbase_pgrest :introspect authorization (#{inspect(other)}) must match plug authorization (#{inspect(plug_auth)})"
    end
  end

  defp pgrest_plug_opts(env) do
    auth_mode = Keyword.get(env, :auth, :api_key)
    auth_mod = resolved_authorization(env, auth_mode)

    defaults = [
      repo: Keyword.get(env, :repo, @default_repo),
      registry: Keyword.get(env, :registry, @default_registry),
      authorization: auth_mod,
      context_builder: Keyword.get(env, :context_builder, &Context.build/2),
      anonymous?: Keyword.get(env, :anonymous?, &Context.anonymous?/2),
      max_limit: Keyword.get(env, :max_limit, @default_max_limit),
      statement_timeout: Keyword.get(env, :statement_timeout, @default_statement_timeout)
    ]

    passthrough =
      for key <- @pgrest_plug_passthrough_keys,
          Keyword.has_key?(env, key),
          value = Keyword.get(env, key),
          not is_nil(value) do
        {key, value}
      end

    Keyword.merge(defaults, passthrough)
  end

  defp resolved_authorization(env, auth_mode) do
    default = if auth_mode == :rls, do: nil, else: Authorization
    Keyword.get(env, :authorization, default)
  end

  defp init_auth(:api_key), do: :api_key
  defp init_auth(:rls), do: :rls
  defp init_auth({mod, opts}), do: {mod, mod.init(opts)}

  defp init_rate_limit_opts(false), do: nil

  defp init_rate_limit_opts(bucket) do
    RateLimit.init(bucket: bucket, by: :api_key, format: {Error, :rate_limited})
  end

  defp parse_function_permissions!(env) do
    case Keyword.get(env, :function_permissions, %{}) do
      map when is_map(map) ->
        Map.new(map, &parse_function_permission_entry!/1)

      other ->
        raise ArgumentError,
              ":goodbase_pgrest :function_permissions must be a map, got: #{inspect(other)}"
    end
  end

  defp parse_function_permission_entry!({key, opts}) do
    validate_function_permission_key!(key)
    {scope, permission} = Rule.validate!("function_permissions #{inspect(key)}", opts)
    {key, Rule.new("api", scope, permission)}
  end

  defp validate_function_permission_key!({schema, name})
       when is_binary(schema) and is_binary(name),
       do: :ok

  defp validate_function_permission_key!({schema, name, arity})
       when is_binary(schema) and is_binary(name) and is_integer(arity) and arity >= 0,
       do: :ok

  defp validate_function_permission_key!(other) do
    raise ArgumentError,
          ":goodbase_pgrest :function_permissions keys must be {schema, name} or {schema, name, arity}, got: #{inspect(other)}"
  end

  defp maybe_put(keyword, _key, nil), do: keyword
  defp maybe_put(keyword, key, value), do: Keyword.put(keyword, key, value)
end
