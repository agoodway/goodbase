defmodule GoodBase.Runtime.Local.Endpoint do
  @moduledoc """
  Linux filesystem boundary for a single development generation. The effective
  user and root are trusted. No other user may traverse either private directory.
  """

  require Logger

  import Bitwise, only: [band: 2]

  alias GoodBase.Runtime.Contract.Fields

  @type t :: %{socket: :socket.socket(), path: binary(), owner: tuple()}

  @doc "Bind exclusively and restrict the socket before listening."
  @spec open(map()) :: {:ok, t()} | {:error, :unsafe_endpoint}
  def open(%{worktree_id: tree, runtime_id: runtime}) do
    with {:unix, :linux} <- :os.type(),
         true <- Fields.id?(:worktree, tree) and Fields.id?(:runtime, runtime),
         {:ok, uid} <- effective_uid(),
         {:ok, path} <- prepare(uid, tree, runtime),
         {:ok, socket} <- :socket.open(:local, :stream) do
      bind(socket, path, uid)
    else
      _ -> {:error, :unsafe_endpoint}
    end
  end

  defp effective_uid do
    with {:ok, status} <- File.read("/proc/self/status"),
         [uid] <- Regex.run(~r/^Uid:\s+\d+\s+(\d+)\s/m, status, capture: :all_but_first) do
      {:ok, String.to_integer(uid)}
    end
  end

  defp prepare(uid, "wt_" <> digest, "ri_" <> instance) do
    base = "/tmp/gbr-#{uid}"
    directory = Path.join(base, binary_part(digest, 0, 24))

    with {:ok, %{type: :directory, uid: 0, mode: mode}} <- File.lstat("/tmp"),
         true <- band(mode, 0o1000) != 0,
         :ok <- private_directory(base, uid),
         :ok <- private_directory(directory, uid) do
      sweep(directory, uid)
      {:ok, Path.join(directory, instance <> ".sock")}
    end
  end

  defp private_directory(path, uid) do
    if File.lstat(path) == {:error, :enoent}, do: create_private(path)

    case File.lstat(path) do
      {:ok, %{type: :directory, uid: ^uid, mode: mode}} when band(mode, 0o7777) == 0o700 -> :ok
      _ -> :unsafe
    end
  end

  defp create_private(path) do
    case System.cmd("mkdir", ["-m", "700", "--", path], stderr_to_stdout: true) do
      {_, 0} -> :ok
      {_, status} -> Logger.warning("Runtime endpoint mkdir exited with status #{status}")
    end
  rescue
    error in ErlangError ->
      Logger.warning("Runtime endpoint requires mkdir on PATH: #{inspect(error.original)}")
  end

  defp sweep(directory, uid) do
    with {:ok, entries} <- File.ls(directory),
         {:ok, sockets} <- File.read("/proc/net/unix") do
      for <<instance::binary-size(32), ".sock">> = file <- entries,
          Fields.id?(:runtime, "ri_" <> instance),
          path = Path.join(directory, file),
          not String.contains?(sockets, path) do
        remove_stale(path, uid)
      end
    end
  end

  defp remove_stale(path, uid) do
    with {:ok, owner, _} <- socket_file(path, uid),
         {:ok, probe} <- :socket.open(:local, :stream) do
      try do
        if :socket.connect(probe, %{family: :local, path: path}, 0) == {:error, :econnrefused} do
          unlink(path, owner)
        end
      after
        :socket.close(probe)
      end
    end
  end

  defp bind(socket, path, uid) do
    with :ok <- :socket.bind(socket, %{family: :local, path: path}),
         {:ok, owner, _} <- socket_file(path, uid) do
      listen(%{socket: socket, path: path, owner: owner}, uid)
    else
      _ ->
        :socket.close(socket)
        {:error, :unsafe_endpoint}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp listen(%{socket: socket, path: path, owner: owner} = endpoint, uid) do
    with :ok <- File.chmod(path, 0o600),
         {:ok, ^owner, 0o600} <- socket_file(path, uid),
         :ok <- :socket.listen(socket, 8) do
      {:ok, endpoint}
    else
      _ ->
        close(endpoint)
        {:error, :unsafe_endpoint}
    end
  end

  defp socket_file(path, uid) do
    case File.lstat(path) do
      {:ok, %{uid: ^uid, mode: mode} = stat} when band(mode, 0o170000) == 0o140000 ->
        {:ok, {uid, stat.major_device, stat.minor_device, stat.inode}, band(mode, 0o7777)}

      _ ->
        :unsafe
    end
  end

  @doc "Unlink only the original socket while its inode is still held open."
  @spec close(t()) :: :ok | {:error, term()}
  def close(%{socket: socket, path: path, owner: owner}) do
    unlink(path, owner)
    :socket.close(socket)
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp unlink(path, {uid, _, _, _} = owner) do
    case socket_file(path, uid) do
      {:ok, ^owner, _} -> File.rm(path)
      _ -> :ok
    end
  end
end
