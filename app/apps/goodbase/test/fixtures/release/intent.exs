defmodule FixtureIntent do
  def signed(g, p, key, hex \\ "a") do
    values = [
      "staging",
      "deploy-#{g}",
      g,
      "sha256:" <> String.duplicate(hex, 64),
      p["plugin_fingerprint"]
    ]

    sign = fn phase ->
      msg = JSON.encode!([phase | values] ++ [p["build_id"], p["migration_plan_digest"]])
      :crypto.sign(:eddsa, :none, msg, [key, :ed25519]) |> Base.url_encode64(padding: false)
    end

    pairs = Enum.zip(~w(environment deployment_id generation digest plugin_fingerprint), values)
    env = for {k, v} <- pairs, do: {"GOODBASE_DEPLOY_" <> String.upcase(k), to_string(v)}

    args =
      Enum.flat_map(pairs, fn {k, v} -> ["--" <> String.replace(k, "_", "-"), to_string(v)] end)

    {[{"GOODBASE_DEPLOY_PROOF", sign.("migrate")} | env],
     args ++ ["--proof", sign.("postdeploy")]}
  end
end
