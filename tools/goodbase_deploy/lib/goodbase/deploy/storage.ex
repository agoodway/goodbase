defmodule GoodBase.Deploy.Storage do
  @moduledoc "Deployment records in a private directory, guarded by an exclusive flock."

  def locked(%{coordinator: {:local, dir}}, fun) when is_binary(dir) do
    File.mkdir_p!(dir)

    port =
      Port.open({:spawn_executable, System.find_executable("flock")}, [
        :binary,
        :exit_status,
        args: ["-n", Path.join(dir, "deploy.lock"), "sh", "-c", "echo ready && read finish"]
      ])

    try do
      receive do
        {^port, {:data, "ready\n"}} ->
          try do
            fun.({:file, dir})
          after
            Port.command(port, "done\n")

            receive do
              {^port, {:exit_status, 0}} -> :ok
            after
              3000 -> throw(:storage)
            end
          end

        {^port, {:exit_status, 1}} ->
          {:error, :locked}
      after
        3000 -> {:error, :storage}
      end
    after
      if Port.info(port), do: Port.close(port)
    end
  end

  def locked(_, _), do: {:error, :config}

  def read({:file, dir}, key) do
    case File.read(Path.join(dir, key)) do
      {:ok, data} -> {JSON.decode!(data), :crypto.hash(:sha256, data)}
      {:error, :enoent} -> {nil, nil}
      _ -> throw(:storage)
    end
  end

  def write({:file, dir} = s, key, expected, data) do
    if elem(read(s, key), 1) != expected, do: throw(:superseded)
    path = Path.join(dir, key)
    raw = JSON.encode!(data)
    File.write!(path <> ".new", raw, [:sync])
    File.rename!(path <> ".new", path)
    :crypto.hash(:sha256, raw)
  end
end
