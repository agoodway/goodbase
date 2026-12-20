defmodule GoodBase.Runtime.Production.Directory.Request do
  @moduledoc "Closed live operations and correlation checks for already projected history replies."

  alias GoodBase.Runtime.Contract.Frame
  alias GoodBase.Runtime.Production.{Fields, Policy, TenantGrant}

  @doc "Normalize before signing. HISTORY verifies the opaque cursor against the authorized cut."
  @spec normalize(TenantGrant.reader(), binary(), map()) ::
          {:ok, map()} | {:error, :invalid_request}
  def normalize(%{operation: op, runtime_id: boot}, request_id, args) do
    with true <- Fields.id?(boot, "ri_") and Fields.id?(request_id, "req_"),
         {:ok, params} <- params(op, args) do
      {:ok, %{request_id: request_id, params: params}}
    else
      _ -> {:error, :invalid_request}
    end
  end

  def normalize(_, _, _), do: {:error, :invalid_request}

  defp params(
         :observation,
         %{"id" => <<"obs_", epoch::binary-size(32), "_", trial::binary-size(32)>>} = args
       )
       when map_size(args) == 1 do
    if Fields.id?(epoch, "") and Fields.id?(trial, ""), do: {:ok, args}
  end

  defp params(:observations, args)
       when is_map(args) and not is_struct(args) and map_size(args) <= 3 do
    if Enum.all?(args, &filter?/1), do: {:ok, Map.put_new(args, "limit", 10)}
  end

  defp params(_, _), do: :error

  defp filter?({"action", action}), do: Fields.label?(action)
  defp filter?({"limit", limit}), do: limit in 1..25

  defp filter?({"cursor", token}) when is_binary(token) and byte_size(token) in 1..2048,
    do: Regex.match?(~r/\A[A-Za-z0-9_.-]+\z/, token)

  defp filter?(_), do: false

  @doc "Match the selected boot, request and resource before returning a successful envelope."
  @spec verify(term(), TenantGrant.reader(), map(), Policy.t()) :: {:ok, map()} | {:error, atom()}
  def verify(
        {:ok,
         %{
           "version" => 1,
           "profile" => "production",
           "schema" => "runtime.production.v1",
           "worktree_id" => nil,
           "redaction" => "prod-v1",
           "coverage" => %{"scope" => "production_node"},
           "ok" => true,
           "error" => nil,
           "status" => status,
           "data" => %{} = data,
           "request_id" => id,
           "runtime_id" => boot,
           "deployment" => deployment,
           "operation" => operation
         } = envelope},
        %{runtime_id: boot, deployment: deployment, operation: op},
        %{request_id: id, params: params},
        policy
      )
      when status in ["complete", "partial"] do
    with true <- operation == Atom.to_string(op),
         true <- matches?(op, data, params, boot),
         {:ok, <<size::32, _::binary>>} <- Frame.encode(:response, envelope),
         true <- size <= Policy.limits(policy).response_bytes do
      {:ok, envelope}
    else
      _ -> {:error, :node_unavailable}
    end
  end

  def verify({:error, reason}, _, _, _)
      when reason in [
             :forbidden,
             :invalid_request,
             :not_found,
             :node_unavailable,
             :deadline,
             :store_unavailable,
             :policy_unavailable,
             :incompatible_version,
             :rate_limited
           ],
      do: {:error, reason}

  def verify(_, _, _, _), do: {:error, :node_unavailable}

  defp matches?(:observation, %{"observation_id" => id} = data, %{"id" => id}, boot),
    do: Map.get(data, "runtime_id", boot) == boot

  defp matches?(:observations, data, _, boot), do: Map.get(data, "runtime_id", boot) == boot
  defp matches?(_, _, _, _), do: false
end
