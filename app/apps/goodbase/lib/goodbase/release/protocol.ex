defmodule GoodBase.Release.Protocol do
  @moduledoc "Validates signed release commands against metadata embedded in the package."
  alias GoodBase.DataMigration.{Deployment, PluginSource}

  @build System.get_env("GOODBASE_BUILD_ID")
  @doc "The build embedded in this artifact, independent of the current rollout."
  @spec build_id() :: String.t() | nil
  def build_id, do: @build

  @doc "Recompile when the image build identifier changes."
  @spec __mix_recompile__?() :: boolean()
  def __mix_recompile__?, do: @build != System.get_env("GOODBASE_BUILD_ID")

  @fields ~w(environment deployment_id generation digest plugin_fingerprint)a
  @flags for k <- @fields ++ [:proof],
             into: %{},
             do: {"--" <> String.replace(to_string(k), "_", "-"), k}

  @doc "Return the public artifact metadata used by the coordinator."
  @spec plan(map()) :: map()
  def plan(plan) do
    digest = PluginSource.build!(GoodBase.Plugins.Deployment.catalog!()).digest

    %{
      build_id: Map.get(plan, :build_id, @build),
      migration_plan_digest: digest,
      plugin_fingerprint: plan.fingerprint
    }
  end

  @doc "Allow standalone commands only without coordinated deployment settings."
  @spec standalone?() :: boolean()
  def standalone? do
    is_nil(System.get_env("GOODBASE_COORDINATED_ENVIRONMENT")) and
      not Enum.any?(System.get_env(), fn {k, _} ->
        String.starts_with?(k, "GOODBASE_DEPLOY_") and k != "GOODBASE_DEPLOY_PUBLIC_KEY"
      end)
  end

  @doc "Verify the pre-rollout proof supplied by the release environment."
  @spec migration(map()) :: {:ok | :error, map()}
  def migration(plan) do
    fields = Map.new(@fields ++ [:proof], fn k -> {k, env(k)} end)
    verify(fields, "migrate", plan)
  end

  @doc "Parse exactly one value per known flag, rejecting malformed argument lists."
  @spec parse([String.t()]) :: map()
  def parse(args) do
    Enum.chunk_every(args, 2)
    |> Enum.reduce_while(%{}, fn
      [flag, value], acc when is_map_key(@flags, flag) ->
        key = Map.fetch!(@flags, flag)
        if Map.has_key?(acc, key), do: {:halt, %{}}, else: {:cont, Map.put(acc, key, value)}

      _, _ ->
        {:halt, %{}}
    end)
  end

  @doc "Bind the proof to its phase, identity, plugin fingerprint and packaged plan."
  @spec verify(map(), String.t(), map()) :: {:ok | :error, map()}
  def verify(%{generation: n} = fields, phase, plan) when is_integer(n),
    do: verify(%{fields | generation: Integer.to_string(n)}, phase, plan)

  def verify(fields, phase, plan) do
    local = plan(plan)

    with gen when is_binary(gen) and byte_size(gen) <= 19 <- fields[:generation],
         {n, ""} <- Integer.parse(gen),
         true <- Integer.to_string(n) == gen,
         intent =
           fields
           |> Map.take(@fields)
           |> Map.merge(%{
             generation: n,
             build_id: local.build_id,
             plan_digest: local.migration_plan_digest
           }),
         true <- Deployment.valid?(intent),
         true <-
           Enum.all?(
             [intent.environment, intent.deployment_id, intent.build_id],
             &Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_.-]{0,127}\z/, &1)
           ),
         :ok <- validate_package(intent, local, phase, fields[:proof]) do
      {:ok, intent}
    else
      {:invalid, identity} -> {:error, identity}
      _ -> {:error, %{}}
    end
  end

  defp validate_package(intent, local, phase, proof) do
    if intent.plugin_fingerprint == local.plugin_fingerprint and
         System.get_env("GOODBASE_COORDINATED_ENVIRONMENT") in [nil, intent.environment] and
         env(:build_id) in [nil, intent.build_id] and
         env(:migration_plan_digest) in [nil, intent.plan_digest] and
         signed?(phase, intent, proof) do
      :ok
    else
      {:invalid, identity(intent)}
    end
  end

  defp env(k), do: System.get_env("GOODBASE_DEPLOY_" <> String.upcase(to_string(k)))

  defp signed?(phase, i, proof) do
    message =
      JSON.encode!([
        phase,
        i.environment,
        i.deployment_id,
        i.generation,
        i.digest,
        i.plugin_fingerprint,
        i.build_id,
        i.plan_digest
      ])

    with {:ok, <<key::binary-size(32)>>} <- Base.decode64(env(:public_key) || ""),
         {:ok, <<signature::binary-size(64)>>} <- Base.url_decode64(proof || "", padding: false) do
      :crypto.verify(:eddsa, :none, message, signature, [key, :ed25519])
    else
      _ -> false
    end
  end

  @doc "Select public deployment fields for the final report."
  @spec identity(map()) :: map()
  def identity(i), do: Map.take(i, @fields)

  @doc "Pair a process exit code with a redacted postdeploy report."
  @spec result(map(), atom(), integer(), atom(), integer()) :: {0 | 1 | 75, map()}
  def result(identity, status, count, reason \\ :plugin_blocked, pending \\ 1) do
    {code, failures} =
      case status do
        :ok -> {0, []}
        :busy -> {75, []}
        :stale -> {1, ["stale_attempt"]}
        :blocked -> {1, [to_string(reason)]}
      end

    {code,
     Map.merge(identity, %{
       phase: :post_deploy,
       status: status,
       completed: count,
       pending: if(code == 0, do: 0, else: max(pending, 1)),
       failures: failures
     })}
  end
end
