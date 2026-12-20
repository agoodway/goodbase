defmodule GoodBase.ReleaseProtocolTest do
  use ExUnit.Case, async: false
  alias GoodBase.DataMigration.PluginSource
  alias GoodBase.Plugins.Deployment
  alias GoodBase.Release.Protocol

  defp fixture(name) do
    Path.expand(
      "../../../../../tools/goodbase_deploy/test/fixtures/release/#{name}.json",
      __DIR__
    )
    |> File.read!()
    |> JSON.decode!()
  end

  defp with_env(overrides, fun) do
    keys =
      Enum.uniq(
        Map.keys(overrides) ++
          ~w(
            GOODBASE_COORDINATED_ENVIRONMENT
            GOODBASE_DEPLOY_PUBLIC_KEY
            GOODBASE_DEPLOY_ENVIRONMENT
            GOODBASE_DEPLOY_DEPLOYMENT_ID
            GOODBASE_DEPLOY_GENERATION
            GOODBASE_DEPLOY_DIGEST
            GOODBASE_DEPLOY_PLUGIN_FINGERPRINT
            GOODBASE_DEPLOY_PROOF
            GOODBASE_DEPLOY_BUILD_ID
            GOODBASE_DEPLOY_MIGRATION_PLAN_DIGEST
          )
      )

    saved = Map.new(keys, &{&1, System.get_env(&1)})

    try do
      Enum.each(keys, &System.delete_env/1)

      Enum.each(overrides, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)

      fun.()
    after
      Enum.each(saved, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)
    end
  end

  defp sign(priv, phase, fields, build_id, plan_digest) do
    message =
      JSON.encode!([
        phase,
        fields.environment,
        fields.deployment_id,
        fields.generation,
        fields.digest,
        fields.plugin_fingerprint,
        build_id,
        plan_digest
      ])

    :crypto.sign(:eddsa, :none, message, [priv, :ed25519])
    |> Base.url_encode64(padding: false)
  end

  test "final reports agree with coordinator fixtures and redact internal reasons" do
    for {name, code, status, count} <- [
          {"success", 0, :ok, 1},
          {"empty", 0, :ok, 0},
          {"busy", 75, :busy, 0},
          {"blocked", 1, :blocked, 1},
          {"stale", 1, :stale, 1}
        ] do
      {^code, report} = Protocol.result(fixture("intent"), status, count)
      assert JSON.decode!(JSON.encode!(report)) == fixture(name)
    end
  end

  test "standalone?/0 rejects coordinated environment or partial GOODBASE_DEPLOY_* variables" do
    with_env(%{}, fn -> assert Protocol.standalone?() end)

    with_env(%{"GOODBASE_DEPLOY_PUBLIC_KEY" => Base.encode64(:binary.copy(<<1>>, 32))}, fn ->
      assert Protocol.standalone?()
    end)

    with_env(%{"GOODBASE_COORDINATED_ENVIRONMENT" => "production"}, fn ->
      refute Protocol.standalone?()
    end)

    with_env(%{"GOODBASE_DEPLOY_GENERATION" => "1"}, fn ->
      refute Protocol.standalone?()
    end)
  end

  test "parse/1 accepts each known flag once and rejects odd, unknown, or duplicate arguments" do
    valid = [
      "--environment",
      "staging",
      "--deployment-id",
      "deploy-1",
      "--generation",
      "42",
      "--digest",
      "sha256:" <> String.duplicate("a", 64),
      "--plugin-fingerprint",
      String.duplicate("b", 64),
      "--proof",
      "sig"
    ]

    assert %{
             environment: "staging",
             deployment_id: "deploy-1",
             generation: "42",
             proof: "sig"
           } = Protocol.parse(valid)

    assert %{} == Protocol.parse(["--environment"])
    assert %{} == Protocol.parse(["--unknown", "value"])
    assert %{} == Protocol.parse(["--environment", "a", "--environment", "b"])
  end

  test "verify/3 and migration/1 enforce Ed25519 signatures, phase binding, and packaged metadata" do
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
    {other_pub, _} = :crypto.generate_key(:eddsa, :ed25519)
    plan = Map.put(Deployment.plan!(), :build_id, "build-test")
    local = Protocol.plan(plan)
    assert local.migration_plan_digest == PluginSource.build!(Deployment.catalog!()).digest

    base = %{
      environment: "staging",
      deployment_id: "deploy-42",
      generation: 42,
      digest: "sha256:" <> String.duplicate("a", 64),
      plugin_fingerprint: local.plugin_fingerprint
    }

    migrate_sig = sign(priv, "migrate", base, local.build_id, local.migration_plan_digest)
    post_sig = sign(priv, "postdeploy", base, local.build_id, local.migration_plan_digest)

    env = %{
      "GOODBASE_COORDINATED_ENVIRONMENT" => "staging",
      "GOODBASE_DEPLOY_PUBLIC_KEY" => Base.encode64(pub),
      "GOODBASE_DEPLOY_ENVIRONMENT" => base.environment,
      "GOODBASE_DEPLOY_DEPLOYMENT_ID" => base.deployment_id,
      "GOODBASE_DEPLOY_GENERATION" => "42",
      "GOODBASE_DEPLOY_DIGEST" => base.digest,
      "GOODBASE_DEPLOY_PLUGIN_FINGERPRINT" => base.plugin_fingerprint,
      "GOODBASE_DEPLOY_PROOF" => migrate_sig
    }

    with_env(env, fn ->
      assert {:ok, verified} = Protocol.migration(plan)
      assert verified.generation == 42
      assert verified.plan_digest == local.migration_plan_digest
      assert {:ok, _} = Protocol.verify(Map.put(base, :proof, post_sig), "postdeploy", plan)

      assert {:error, _} =
               Protocol.verify(Map.put(base, :proof, migrate_sig), "postdeploy", plan)

      assert {:error, _} =
               Protocol.verify(
                 Map.merge(base, %{
                   digest: "sha256:" <> String.duplicate("f", 64),
                   proof: post_sig
                 }),
                 "postdeploy",
                 plan
               )

      assert {:error, _} =
               Protocol.verify(
                 Map.merge(base, %{
                   plugin_fingerprint: String.duplicate("0", 64),
                   proof: post_sig
                 }),
                 "postdeploy",
                 plan
               )
    end)

    with_env(Map.put(env, "GOODBASE_DEPLOY_PUBLIC_KEY", Base.encode64(other_pub)), fn ->
      assert {:error, _} = Protocol.migration(plan)
    end)

    with_env(Map.put(env, "GOODBASE_COORDINATED_ENVIRONMENT", "production"), fn ->
      assert {:error, _} = Protocol.migration(plan)
    end)

    with_env(Map.put(env, "GOODBASE_DEPLOY_BUILD_ID", "wrong-build"), fn ->
      assert {:error, _} = Protocol.migration(plan)
    end)

    with_env(
      Map.put(env, "GOODBASE_DEPLOY_MIGRATION_PLAN_DIGEST", String.duplicate("0", 64)),
      fn ->
        assert {:error, _} = Protocol.migration(plan)
      end
    )
  end
end
