defmodule Mix.Tasks.Goodbase.Gen.HordeWorker do
  @shortdoc "Generates a Horde-managed distributed worker or cluster singleton in a user app"

  @moduledoc """
  Generates a Horde-managed worker module and test file in a user app under `apps/`.

  ## Usage

      mix goodbase.gen.horde_worker MyApp.SessionWorker --app my_app
      mix goodbase.gen.horde_worker MyApp.SessionWorker --app my_app --durex
      mix goodbase.gen.horde_worker MyApp.Reconciler --app my_app --singleton
      mix goodbase.gen.horde_worker MyApp.SessionWorker --app my_app --key session

  ## Options

    * `--app` - target user OTP app under `apps/<app>`. Required when run from
      the umbrella root; inferred when run inside a user app directory.
      Upstream apps are rejected.
    * `--singleton` - generate a cluster-wide singleton (`via/0`, `ensure_started/0`,
      `restart: :permanent`) instead of a keyed worker (`via/1`, `ensure_started/1`,
      `restart: :transient`).
    * `--durex` - wire Durex state checkpointing (`GoodBase.Durex.Store`) into
      `init/1` and `terminate/2` along with `serialize/1`, `deserialize/1`, and
      `checkpoint_key/1` callbacks.
    * `--key` - snake_case atom name for the registry key tag. Defaults to the
      underscored final segment of the module name.
    * `--force` - overwrite existing files without prompting.
  """

  use Mix.Task

  alias Mix.Generator

  @module_regex ~r/\A[A-Z][A-Za-z0-9_]*(\.[A-Z][A-Za-z0-9_]*)*\z/
  @atom_regex ~r/\A[a-z][a-z0-9_]*\z/

  defp upstream_apps do
    Application.get_env(:goodbase, :upstream_apps, [:goodbase, :goodbase_web])
    |> Enum.map(&Atom.to_string/1)
  end

  @switches [
    app: :string,
    singleton: :boolean,
    durex: :boolean,
    key: :string,
    force: :boolean
  ]

  @impl Mix.Task
  @doc "Runs the generator with CLI `args`."
  @spec run([String.t()]) :: :ok
  def run(args) do
    opts = parse_args!(args)
    app_dir = resolve_app_dir!(opts.app)
    rel_path = Macro.underscore(opts.module)
    worker_path = Path.join([app_dir, "lib", "#{rel_path}.ex"])
    test_path = Path.join([app_dir, "test", "#{rel_path}_test.exs"])
    create_opts = [force: opts.force]

    Generator.create_file(worker_path, worker_source(opts), create_opts)
    Generator.create_file(test_path, test_source(opts), create_opts)
    print_next_steps(opts)
    :ok
  end

  defp parse_args!(args) do
    {parsed, positional, invalid} = OptionParser.parse(args, strict: @switches)

    if invalid != [] do
      bad = Enum.map_join(invalid, ", ", fn {opt, _} -> opt end)
      Mix.raise("unknown option(s): #{bad}")
    end

    module = parse_module!(positional)
    app = parse_app!(parsed[:app])
    key = parse_key!(parsed[:key], module)

    %{
      module: module,
      app: app,
      key: key,
      singleton?: Keyword.get(parsed, :singleton, false),
      durex?: Keyword.get(parsed, :durex, false),
      force: Keyword.get(parsed, :force, false)
    }
  end

  defp parse_module!([module]) do
    unless Regex.match?(@module_regex, module) do
      Mix.raise(
        "invalid module name #{inspect(module)}: expected a PascalCase module like MyApp.SessionWorker"
      )
    end

    module
  end

  defp parse_module!(_other) do
    Mix.raise(
      "expected a single module name, for example: mix goodbase.gen.horde_worker MyApp.SessionWorker --app my_app"
    )
  end

  defp parse_app!(nil) do
    case Mix.Project.config()[:app] do
      nil ->
        Mix.raise("missing --app option (pass --app my_app to target apps/my_app)")

      app ->
        app |> Atom.to_string() |> validate_app!()
    end
  end

  defp parse_app!(app), do: validate_app!(app)

  defp validate_app!(app) do
    if app in upstream_apps() do
      Mix.raise(
        "refusing to generate into upstream app #{inspect(app)}; pass your user app with --app <my_app>"
      )
    end

    unless Regex.match?(@atom_regex, app) do
      Mix.raise(
        "invalid --app #{inspect(app)}: expected lowercase letters, digits, and underscores"
      )
    end

    app
  end

  defp parse_key!(nil, module) do
    module
    |> String.split(".")
    |> List.last()
    |> Macro.underscore()
  end

  defp parse_key!(key, _module) do
    unless Regex.match?(@atom_regex, key) do
      Mix.raise(
        "invalid --key #{inspect(key)}: expected lowercase letters, digits, and underscores"
      )
    end

    key
  end

  defp resolve_app_dir!(app) do
    umbrella_candidate = Path.join(["apps", app])
    cwd_matches_app? = Path.basename(File.cwd!()) == app and File.exists?("mix.exs")

    cond do
      File.dir?(umbrella_candidate) ->
        umbrella_candidate

      cwd_matches_app? ->
        "."

      true ->
        Mix.raise("user app directory #{umbrella_candidate} does not exist")
    end
  end

  defp worker_source(%{singleton?: true, module: module, key: key, durex?: durex?}) do
    """
    defmodule #{module} do
      @moduledoc \"\"\"
      Cluster-wide singleton managed by `GoodBase.Horde`.
      \"\"\"

      use GenServer, restart: :permanent, shutdown: 10_000
    #{durex_use_block(durex?)}
      @key :#{key}

      @doc "Returns the Horde registry `:via` tuple for this singleton."
      @spec via() :: GenServer.name()
      def via, do: GoodBase.Horde.via(@key)

      @doc "Returns the running singleton pid, or `nil` if not started."
      @spec whereis() :: pid() | nil
      def whereis, do: GoodBase.Horde.whereis(@key)

      @doc "Starts the singleton registered in `GoodBase.Horde.Registry`."
      @spec start_link(keyword()) :: GenServer.on_start()
      def start_link(opts \\\\ []) do
        GenServer.start_link(__MODULE__, opts, name: via())
      end

      @doc "Starts the singleton under `GoodBase.Horde` if not already running."
      @spec ensure_started(keyword()) :: {:ok, pid()} | {:error, term()}
      def ensure_started(opts \\\\ []) do
        child_spec = Supervisor.child_spec({__MODULE__, opts}, id: @key)
        GoodBase.Horde.ensure_started(@key, child_spec)
      end

      @impl true
      def init(opts) do
        Process.flag(:trap_exit, true)
    #{durex_init_body(durex?, "%{opts: opts, data: %{}}", "%{opts: opts}")}
      end

      @impl true
    #{durex_terminate_body(durex?)}#{durex_callbacks_block(durex?, true)}
    end
    """
  end

  defp worker_source(%{singleton?: false, module: module, key: key, durex?: durex?}) do
    """
    defmodule #{module} do
      @moduledoc \"\"\"
      Keyed distributed worker managed by `GoodBase.Horde`.
      \"\"\"

      use GenServer, restart: :transient, shutdown: 10_000
    #{durex_use_block(durex?)}
      @doc "Returns the Horde registry `:via` tuple for `id`."
      @spec via(term()) :: GenServer.name()
      def via(id), do: GoodBase.Horde.via({:#{key}, id})

      @doc "Returns the running worker pid for `id`, or `nil`."
      @spec whereis(term()) :: pid() | nil
      def whereis(id), do: GoodBase.Horde.whereis({:#{key}, id})

      @doc "Starts a worker for `id` registered in `GoodBase.Horde.Registry`."
      @spec start_link(term()) :: GenServer.on_start()
      def start_link(id) do
        GenServer.start_link(__MODULE__, id, name: via(id))
      end

      @doc "Starts the worker for `id` under `GoodBase.Horde` if not already running."
      @spec ensure_started(term()) :: {:ok, pid()} | {:error, term()}
      def ensure_started(id) do
        key = {:#{key}, id}
        child_spec = Supervisor.child_spec({__MODULE__, id}, id: key)
        GoodBase.Horde.ensure_started(key, child_spec)
      end

      @doc "Terminates the worker for `id` if running."
      @spec stop(term()) :: :ok
      def stop(id) do
        case whereis(id) do
          pid when is_pid(pid) ->
            _ = GoodBase.Horde.terminate_child(pid)
            :ok

          nil ->
            :ok
        end
      end

      @impl true
      def init(id) do
        Process.flag(:trap_exit, true)
    #{durex_init_body(durex?, "%{id: id, data: %{}}", "%{id: id}")}
      end

      @impl true
    #{durex_terminate_body(durex?)}#{durex_callbacks_block(durex?, false)}
    end
    """
  end

  defp durex_use_block(false), do: ""

  defp durex_use_block(true) do
    """

      use Durex,
        store: GoodBase.Durex.Store,
        interval: 30_000,
        ttl: 300,
        version: 1
    """
  end

  defp durex_init_body(false, _durex_state, plain_state), do: "    {:ok, #{plain_state}}"

  defp durex_init_body(true, durex_state, _plain_state) do
    """
        state = Durex.start_sync(__MODULE__, #{durex_state})

        case Durex.maybe_restore(__MODULE__, state) do
          {:ok, nil} -> {:ok, state}
          {:ok, restored} -> {:ok, Map.merge(state, restored)}
        end
    """
    |> String.trim_trailing()
  end

  defp durex_terminate_body(false), do: "  def terminate(_reason, _state), do: :ok"

  defp durex_terminate_body(true) do
    """
      def terminate(_reason, state) do
        Durex.checkpoint(__MODULE__, state)
      end
    """
    |> String.trim_trailing()
  end

  defp durex_callbacks_block(false, _singleton?), do: ""

  defp durex_callbacks_block(true, singleton?) do
    checkpoint_key_impl =
      if singleton? do
        "  def checkpoint_key(_state), do: Atom.to_string(@key)"
      else
        "  def checkpoint_key(%{id: id}), do: to_string(id)"
      end

    """

      @impl Durex
      def serialize(state), do: Map.take(state, [:data])

      @impl Durex
      def deserialize(data), do: %{data: Map.get(data, "data", %{})}

      @impl Durex
    #{checkpoint_key_impl}
    """
    |> String.trim_trailing()
  end

  defp test_source(%{singleton?: true, module: module, durex?: durex?}) do
    case_module = if durex?, do: "GoodBase.DataCase", else: "ExUnit.Case"

    """
    defmodule #{module}Test do
      use #{case_module}, async: false

      alias #{module}

      test "ensure_started/0 starts a single cluster-wide process" do
        assert {:ok, pid} = #{short_name(module)}.ensure_started()
        on_exit(fn -> GoodBase.Horde.terminate_child(pid) end)

        assert #{short_name(module)}.whereis() == pid
        assert {:ok, ^pid} = #{short_name(module)}.ensure_started()
      end
    end
    """
  end

  defp test_source(%{singleton?: false, module: module, durex?: durex?}) do
    case_module = if durex?, do: "GoodBase.DataCase", else: "ExUnit.Case"

    """
    defmodule #{module}Test do
      use #{case_module}, async: false

      alias #{module}

      test "ensure_started/1 starts, locates, and stops a keyed worker" do
        id = "test-\#{System.unique_integer([:positive])}"
        assert {:ok, pid} = #{short_name(module)}.ensure_started(id)
        on_exit(fn -> GoodBase.Horde.terminate_child(pid) end)

        assert #{short_name(module)}.whereis(id) == pid
        assert {:ok, ^pid} = #{short_name(module)}.ensure_started(id)

        ref = Process.monitor(pid)
        assert :ok = #{short_name(module)}.stop(id)
        assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
      end
    end
    """
  end

  defp short_name(module), do: module |> String.split(".") |> List.last()

  defp print_next_steps(%{module: module, singleton?: singleton?}) do
    Mix.shell().info("""

    Next steps:

    1. Allow #{module} in config/user_app.exs (if you use :allowed_modules):

        config :goodbase, GoodBase.Horde,
          allowed_modules: [#{module}]
    """)

    if singleton? do
      Mix.shell().info("""
      2. Bootstrap the singleton from your user app's Application.start/2:

          {Task, fn -> #{module}.ensure_started() end}
      """)
    end
  end
end
