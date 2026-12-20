defmodule GoodBase.Runtime.Identity do
  @moduledoc """
  Owns one local generation's public identity. The physical umbrella path is
  hashed at startup and never retained. Losing the owner removes the identity.
  """

  use GenServer

  alias GoodBase.Runtime.{Diagnostics, Local}

  @type t :: %{
          worktree_id: String.t(),
          runtime_id: String.t(),
          started_at: String.t(),
          environment: String.t(),
          build_id: String.t() | nil,
          started_mono_ms: integer()
        }

  @doc "Starts the identity owner under a local generation."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(options) do
    GenServer.start_link(__MODULE__, options, name: Keyword.get(options, :name, __MODULE__))
  end

  @doc "Reads the active identity without starting any processes."
  @spec current(atom()) :: {:ok, t()} | {:error, :disabled}
  def current(name \\ __MODULE__) do
    with true <- Local.build?(),
         [{:identity, identity}] <- :ets.lookup(name, :identity) do
      {:ok, identity}
    else
      _ -> {:error, :disabled}
    end
  rescue
    ArgumentError -> {:error, :disabled}
  end

  @impl true
  def init(options) do
    with true <- Local.build?(),
         {:ok, path} <- app_dir(options),
         true <- File.regular?(Path.join(path, "mix.exs")),
         true <- File.regular?(Path.join(path, "umbrella_apps.exs")) do
      identity = %{
        worktree_id: "wt_" <> Base.encode16(:crypto.hash(:sha256, path), case: :lower),
        runtime_id: "ri_" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower),
        started_at: DateTime.to_iso8601(DateTime.utc_now(:millisecond)),
        started_mono_ms: System.monotonic_time(:millisecond),
        environment: "dev",
        build_id: Diagnostics.build_id()
      }

      table = :ets.new(Keyword.get(options, :name, __MODULE__), [:named_table, :protected])
      :ets.insert(table, {:identity, identity})
      {:ok, table}
    else
      _ -> {:stop, :disabled}
    end
  end

  defp app_dir(options) do
    if Local.environment() == :test and Keyword.has_key?(options, :app_dir),
      do: Keyword.fetch(options, :app_dir),
      else: File.read_link("/proc/self/cwd")
  end
end
