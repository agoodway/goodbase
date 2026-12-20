defmodule GoodBase.Deploy.Evidence do
  @moduledoc """
  Phase-specific coordinator attestations. Sign only after pinning the artifact,
  and issue the second signature only after observing the replacement fleet.
  The release holds the verification key alone.
  """
  def env(t, r) do
    case proof(t, r, "migrate") do
      nil -> %{}
      signature -> %{"GOODBASE_DEPLOY_PROOF" => signature}
    end
  end

  def args(t, r) do
    case proof(t, r, "postdeploy") do
      nil -> []
      signature -> ["--proof", signature]
    end
  end

  defp proof(%{signer: sign}, r, phase) when is_function(sign, 1) do
    message =
      JSON.encode!([
        phase,
        r.environment,
        r.deployment_id,
        r.generation,
        r.digest,
        r.plugin_fingerprint,
        r.build_id,
        r.migration_plan_digest
      ])

    <<signature::binary-size(64)>> = sign.(message)
    Base.url_encode64(signature, padding: false)
  end

  defp proof(_, %{environment: "development"}, _), do: nil
  defp proof(_, _, _), do: raise(ArgumentError, "missing deployment signer")
end
