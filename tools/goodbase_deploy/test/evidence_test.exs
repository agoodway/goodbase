defmodule GoodBase.Deploy.EvidenceTest do
  use ExUnit.Case, async: true
  alias GoodBase.Deploy.Evidence

  test "signatures bind the phase and all seven fields without sending the signing key" do
    {public, secret} = :crypto.generate_key(:eddsa, :ed25519)
    t = %{signer: fn message -> :crypto.sign(:eddsa, :none, message, [secret, :ed25519]) end}

    r = %{
      environment: "stage",
      deployment_id: "id",
      generation: 1,
      digest: "image",
      plugin_fingerprint: "plugins",
      build_id: "build",
      migration_plan_digest: "plan"
    }

    %{"GOODBASE_DEPLOY_PROOF" => proof} = Evidence.env(t, r)
    assert ["--proof", post] = Evidence.args(t, r)
    refute proof == post

    for {phase, signature} <- [{"migrate", proof}, {"postdeploy", post}] do
      bytes = Base.url_decode64!(signature, padding: false)

      assert :crypto.verify(
               :eddsa,
               :none,
               JSON.encode!([phase, "stage", "id", 1, "image", "plugins", "build", "plan"]),
               bytes,
               [public, :ed25519]
             )
    end

    assert_raise ArgumentError, fn -> Evidence.env(%{}, r) end
  end
end
