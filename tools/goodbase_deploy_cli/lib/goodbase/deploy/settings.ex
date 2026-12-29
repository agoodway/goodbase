defmodule GoodBase.Deploy.Settings do
  @moduledoc """
  Resolves one named environment into a deployment target.

  The command names the environment. Its settings come from `app/user_deploy.exs`,
  its Fly app from `app/fly.toml` or `app/fly.<environment>.toml`, and its key and
  records from fixed paths under the home directory. Environment variables
  override settings and never select the environment.

  Sources are `:env` (a map of variables), `:environments` (the settings file, or
  `nil` without one) and `:fly` (Fly config contents by file name).
  """
  alias GoodBase.Deploy.{Config, Fly, GoodFlows, SSH}

  @file_name "app/user_deploy.exs"
  @keys %{
    fly: [:provider, :groups, :goodflows],
    ssh: [:provider, :app, :host, :port, :repository, :known_hosts, :goodflows]
  }

  @doc "Reads the sources from the repository root."
  def load(root, env) do
    file = Path.join(root, @file_name)

    %{
      env: env,
      environments: if(File.exists?(file), do: elem(Code.eval_file(file), 0)),
      fly:
        for(
          path <- Path.wildcard(Path.join(root, "app/fly*.toml")),
          into: %{},
          do: {Path.basename(path), File.read!(path)}
        )
    }
  end

  @doc "Builds the runner target, including its signer and record directory."
  def target(name, sources, revision) do
    {adapter, opts, settings} = provider(name, sources)

    if opts.provider == :fly and is_nil(var(sources, "FLY_API_TOKEN")),
      do: stop("FLY_API_TOKEN is not set")

    seed = signing_key(name, opts.app, sources)

    {:ok, adapter,
     Map.merge(opts, %{
       environment: name,
       revision: revision,
       coordinator: {:local, state(name, opts.app, sources)},
       signer: fn msg -> :crypto.sign(:eddsa, :none, msg, [seed, :ed25519]) end
     })
     |> Map.merge(goodflows(name, settings[:goodflows], sources))}
  catch
    {:stop, message} -> {:error, message}
  end

  @doc "Creates the key pair and record directory, keeping any that exist."
  def init(name, sources) do
    {_, opts, _} = provider(name, sources)

    if var(sources, "GOODBASE_DEPLOY_SIGNING_KEY"),
      do: stop("unset GOODBASE_DEPLOY_SIGNING_KEY before initializing a local signing key")

    path = key_path(name, opts.app, sources)
    private_dir!(Path.dirname(path))
    private_dir!(state(name, opts.app, sources))

    unless File.exists?(path) do
      {_, seed} = :crypto.generate_key(:eddsa, :ed25519)
      File.write!(path, Base.encode64(seed) <> "\n", [:exclusive])
      File.chmod!(path, 0o600)
    end

    {public, _} = :crypto.generate_key(:eddsa, :ed25519, decode_key(File.read!(path), path))
    {:ok, %{key: path, public_key: Base.encode64(public), provider: opts.provider, app: opts.app}}
  catch
    {:stop, message} -> {:error, message}
  end

  @doc "Names of the set variables that change a target's settings."
  def overrides(%{env: env}) do
    for {key, value} <- Enum.sort(env),
        value != "",
        key in ~w(GOODBASE_DEPLOY_PROVIDER GOODBASE_DEPLOY_SIGNING_KEY GOODBASE_DEPLOY_STATE GOODBASE_FLY_GROUPS) or
          String.starts_with?(key, "GOODBASE_SSH_"),
        do: key
  end

  defp provider(name, sources) do
    settings = settings(name, sources)

    case var(sources, "GOODBASE_DEPLOY_PROVIDER") || to_string(settings[:provider]) do
      "fly" -> {Fly.Adapter, fly(name, settings, sources), settings}
      "ssh" -> {SSH.Adapter, ssh(settings, sources), settings}
      _ -> stop("#{name} needs provider: :fly or :ssh in #{@file_name}")
    end
  end

  defp settings(name, %{environments: environments} = sources) do
    selected = var(sources, "GOODBASE_DEPLOY_ENVIRONMENT")

    cond do
      environments != nil and not valid_file?(environments) ->
        stop("#{@file_name} must return a list such as [production: [provider: :fly]]")

      name in [nil, ""] ->
        stop("name an environment, such as `just deploy production`. " <> available(environments))

      not Config.name?(name) ->
        stop("#{inspect(name)} is not a valid environment name")

      selected not in [nil, name] ->
        stop("GOODBASE_DEPLOY_ENVIRONMENT is #{selected}, but the command names #{name}")

      environments == nil and var(sources, "GOODBASE_DEPLOY_PROVIDER") == nil ->
        stop("#{@file_name} is missing. " <> available(nil))

      environments == nil ->
        []

      true ->
        case find(environments, name) do
          {_, settings} -> known_keys!(name, settings)
          nil -> stop("#{name} is not in #{@file_name}. " <> available(environments))
        end
    end
  end

  defp find(environments, name),
    do: Enum.find(environments, fn {key, _} -> Atom.to_string(key) == name end)

  defp valid_file?(environments),
    do: Keyword.keyword?(environments) and Enum.all?(environments, &Keyword.keyword?(elem(&1, 1)))

  defp known_keys!(name, settings) do
    case Keyword.keys(settings) -- Map.get(@keys, settings[:provider], Keyword.keys(settings)) do
      [] -> settings
      [key | _] -> stop("#{name} has an unknown setting #{inspect(key)} in #{@file_name}")
    end
  end

  defp available(environments) when environments in [nil, []],
    do: "Create it with, for example, [production: [provider: :fly]]"

  defp available(environments),
    do: "Available: " <> Enum.map_join(environments, ", ", &to_string(elem(&1, 0)))

  defp fly(name, settings, sources) do
    file =
      fly_file(name, sources) ||
        stop("app/fly.#{name}.toml is missing. Copy app/fly.toml and give it its own app")

    app = toml(file, "app", sources)
    if app == "your-app-name", do: stop("set your Fly app name in app/#{file}")
    separate!(name, file, app, sources)

    if var(sources, "GOODBASE_FLY_APP") not in [nil, app],
      do: stop("GOODBASE_FLY_APP does not match #{app} in app/#{file}")

    %{
      provider: :fly,
      app: valid_app!(app),
      dir: Path.expand("app"),
      fly_config: file,
      groups:
        groups(var(sources, "GOODBASE_FLY_GROUPS")) || settings[:groups] ||
          %{"app" => {:web, [toml(file, "primary_region", sources)]}},
      compatible_digest: var(sources, "GOODBASE_COMPATIBLE_DIGEST")
    }
  end

  defp fly_file(name, %{fly: files}) do
    own = "fly.#{name}.toml"

    cond do
      name != "production" and is_map_key(files, own) -> own
      name in ["production", "development"] -> "fly.toml"
      true -> nil
    end
  end

  defp separate!(name, file, app, sources) do
    listed =
      for {key, settings} <- sources.environments || [], settings[:provider] == :fly, do: "#{key}"

    others = if file == "fly.toml", do: listed, else: ["production" | listed]

    for other <- Enum.uniq(others) -- [name],
        other_file = fly_file(other, sources),
        is_map_key(sources.fly, other_file) and toml(other_file, "app", sources) == app do
      stop(
        "#{name} and #{other} both use the Fly app #{app}. Each needs its own fly.toml and app"
      )
    end
  end

  defp toml(file, key, %{fly: files}) do
    case Regex.run(~r/^#{key}\s*=\s*"([^"]+)"/m, Map.get(files, file, "")) do
      [_, value] -> value
      nil -> stop("app/#{file} has no #{key}")
    end
  end

  defp groups(nil), do: nil

  defp groups(json) do
    with {:ok, decoded} when is_map(decoded) and map_size(decoded) > 0 <- JSON.decode(json),
         true <-
           Enum.all?(decoded, &match?({_, [kind, _ | _]} when kind in ["web", "worker"], &1)) do
      Map.new(decoded, fn {name, [kind | regions]} -> {name, {String.to_atom(kind), regions}} end)
    else
      _ -> stop(~s(GOODBASE_FLY_GROUPS must look like {"app":["web","iad"]}))
    end
  end

  defp ssh(settings, sources) do
    known_hosts = Path.expand(ssh_value(:known_hosts, settings, sources))
    unless File.regular?(known_hosts), do: stop("known_hosts file #{known_hosts} does not exist")

    port =
      case Integer.parse(
             to_string(ssh_value(:port, Keyword.put_new(settings, :port, 22), sources))
           ) do
        {port, ""} -> port
        _ -> stop("the SSH port must be a number")
      end

    %{
      provider: :ssh,
      app: valid_app!(ssh_value(:app, settings, sources)),
      host: ssh_value(:host, settings, sources),
      repository: ssh_value(:repository, settings, sources),
      known_hosts: known_hosts,
      port: port
    }
  end

  defp ssh_value(key, settings, sources) do
    name = "GOODBASE_SSH_" <> String.upcase(to_string(key))
    var(sources, name) || settings[key] || stop("set #{key}: in #{@file_name}, or #{name}")
  end

  # The reporter closure holds the key, so inspecting the target never shows it.
  defp goodflows(_, nil, _), do: %{}

  defp goodflows(name, setting, sources) do
    where = "the goodflows: setting of #{name} in #{@file_name}"

    unless Keyword.keyword?(setting),
      do: stop(~s(#{where} must be a list such as [project: "demo"]))

    case Keyword.keys(setting) -- [:project, :url] do
      [] -> :ok
      [key | _] -> stop("#{where} has an unknown key #{inspect(key)}")
    end

    unless Config.name?(setting[:project]),
      do: stop("#{where} needs project: set to a GoodFlows project slug")

    unless setting[:url] == nil or url?(setting[:url]),
      do: stop("#{where} has a url: that is not an http or https URL")

    project = setting[:project]
    origin = var(sources, "GOODFLOWS_URL")
    key = var(sources, "GOODFLOWS_API_KEY")

    problem =
      case Enum.reject(["GOODFLOWS_URL", "GOODFLOWS_API_KEY"], &var(sources, &1)) do
        [] -> if not url?(origin), do: "GOODFLOWS_URL is not an http or https URL"
        [missing] -> "#{missing} is not set"
        missing -> "#{Enum.join(missing, " and ")} are not set"
      end

    if problem do
      warning = "GoodFlows reporting is set for #{name} but #{problem}; deploying without it."
      %{goodflows: %{project: project, warning: warning}}
    else
      config = %{url: origin, project: project, key: key, deployment_url: setting[:url]}
      %{goodflows: %{project: project, report: GoodFlows.reporter(config)}}
    end
  end

  defp url?(url) do
    is_binary(url) and
      match?(
        %URI{scheme: scheme, host: host}
        when scheme in ["http", "https"] and host not in [nil, ""],
        URI.parse(url)
      )
  end

  defp valid_app!(app),
    do: if(Config.name?(app), do: app, else: stop("#{inspect(app)} is not a valid app name"))

  defp signing_key(name, app, sources) do
    if key = var(sources, "GOODBASE_DEPLOY_SIGNING_KEY") do
      decode_key(key, "GOODBASE_DEPLOY_SIGNING_KEY")
    else
      path = key_path(name, app, sources)

      case File.read(path) do
        {:ok, key} -> decode_key(key, path)
        _ -> stop("no signing key at #{path}. Run `just deploy-init #{name}`")
      end
    end
  end

  defp decode_key(key, source) do
    case Base.decode64(String.trim(key)) do
      {:ok, <<seed::binary-size(32)>>} -> seed
      _ -> stop("#{source} must hold a Base64 32-byte Ed25519 key")
    end
  end

  defp key_path(name, app, sources),
    do: Path.join([home(sources), ".config/goodbase/deploy", app, name <> ".key"])

  defp state(name, app, sources) do
    dir =
      var(sources, "GOODBASE_DEPLOY_STATE") ||
        Path.join([home(sources), ".local/state/goodbase/deploy", app, name])

    if Path.type(dir) == :absolute,
      do: dir,
      else: stop("GOODBASE_DEPLOY_STATE must be an absolute path")
  end

  defp home(sources), do: var(sources, "HOME") || stop("HOME is not set")

  defp private_dir!(dir) do
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
  end

  defp var(%{env: env}, key), do: if(env[key] != "", do: env[key])

  defp stop(message), do: throw({:stop, message})
end
