defmodule GoodBase.Deploy.Storage do
  @moduledoc "Conditional JSON object storage. Local operations require the enclosing flock."
  alias GoodBase.Deploy.Command

  def locked(%{coordinator: {:local, dir}, environment: "development"}, fun)
      when is_binary(dir) do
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
            fun.({:file, dir}, :local)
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

  def locked(%{coordinator: {:github, workflow, bucket}, environment: env}, fun) do
    with "true" <- System.get_env("GITHUB_ACTIONS"),
         ^workflow <- System.get_env("GITHUB_WORKFLOW_REF"),
         true <- is_binary(workflow) and workflow != "",
         ^env <- System.get_env("GOODBASE_DEPLOY_ENVIRONMENT"),
         true <- is_binary(bucket) and Regex.match?(~r/\A[a-z0-9][a-z0-9.-]{2,62}\z/, bucket),
         [n, id, a] <- Enum.map(~w(GITHUB_RUN_NUMBER GITHUB_RUN_ID GITHUB_RUN_ATTEMPT), &number/1),
         true <- Enum.all?([n, id, a], &is_integer/1) do
      fun.({:s3, bucket, env}, %{
        "workflow" => workflow,
        "number" => n,
        "id" => id,
        "attempt" => a
      })
    else
      _ -> {:error, :config}
    end
  end

  def locked(_, _), do: {:error, :config}

  defp number(key) do
    case Integer.parse(System.get_env(key, "")) do
      {n, ""} when n > 0 and n <= 9_223_372_036_854_775_807 -> n
      _ -> nil
    end
  end

  def read({:file, dir}, key) do
    case File.read(Path.join(dir, key)) do
      {:ok, data} -> {JSON.decode!(data), :crypto.hash(:sha256, data)}
      {:error, :enoent} -> {nil, nil}
      _ -> throw(:storage)
    end
  end

  def read({:s3, _, _} = store, key) do
    temp(fn path ->
      case request(store, key, "get-object", [path]) do
        {:ok, 0, json} ->
          {JSON.decode!(File.read!(path)), etag(json)}

        {:ok, _, msg} ->
          if String.contains?(msg, "(NoSuchKey)"), do: {nil, nil}, else: throw(:storage)

        _ ->
          throw(:storage)
      end
    end)
  end

  def write({:file, dir} = s, key, expected, data) do
    if elem(read(s, key), 1) != expected, do: throw(:superseded)
    path = Path.join(dir, key)
    raw = JSON.encode!(data)
    File.write!(path <> ".new", raw, [:sync])
    File.rename!(path <> ".new", path)
    :crypto.hash(:sha256, raw)
  end

  def write({:s3, _, _} = s, key, expected, data) do
    temp(fn path ->
      File.write!(path, JSON.encode!(data))
      guard = if expected, do: ["--if-match", expected], else: ["--if-none-match", "*"]

      case request(s, key, "put-object", ["--body", path | guard]) do
        {:ok, 0, json} -> etag(json)
        _ -> throw(:storage)
      end
    end)
  end

  defp etag(json) do
    case JSON.decode!(json) do
      %{"ETag" => tag} when is_binary(tag) and tag != "" -> tag
      _ -> throw(:storage)
    end
  end

  defp request({:s3, bucket, env}, key, op, args) do
    Command.exec(
      "aws",
      [
        "s3api",
        op,
        "--bucket",
        bucket,
        "--key",
        env <> "/" <> key,
        "--no-cli-pager",
        "--output",
        "json" | args
      ],
      30_000,
      merge: true
    )
  end

  defp temp(fun) do
    dir = Path.join(System.tmp_dir!(), Base.url_encode64(:crypto.strong_rand_bytes(20)))
    File.mkdir!(dir)

    try do
      File.chmod!(dir, 0o700)
      fun.(Path.join(dir, "object"))
    after
      File.rm_rf!(dir)
    end
  end
end
