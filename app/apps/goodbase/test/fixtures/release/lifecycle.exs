Code.require_file("intent.exs", __DIR__)

{pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
System.put_env("GOODBASE_DEPLOY_PUBLIC_KEY", Base.encode64(pub))
System.put_env("GOODBASE_COORDINATED_ENVIRONMENT", "staging")

case System.argv() do
  ["mix"] ->
    alias GoodBase.Release
    alias GoodBase.Release.Protocol

    plan =
      GoodBase.Plugins.Deployment.plan!() |> Protocol.plan() |> JSON.encode!() |> JSON.decode!()

    {env, args} = FixtureIntent.signed(1, plan, priv)
    System.put_env(env)
    :ok = Release.migrate()
    {:ok, _} = Release.postdeploy(Protocol.parse(args))
    {:ok, _} = Release.postdeploy(Protocol.parse(args))

  [bin] ->
    invoke = fn cmd, args, env ->
      {out, 0} = System.cmd(Path.join(bin, cmd), args, env: env)
      out |> String.trim() |> String.split("\n") |> List.last()
    end

    plan = invoke.("data-migrations", ["plan"], []) |> JSON.decode!()
    {env, args} = FixtureIntent.signed(1, plan, priv)
    invoke.("migrate", [], env)

    for _ <- 1..2 do
      %{"generation" => 1} = invoke.("postdeploy", args, []) |> JSON.decode!()

      %{"migrate" => "ok", "postdeploy" => "ok", "generation" => 1} =
        invoke.("data-migrations", ["status"], []) |> JSON.decode!()
    end
end

IO.puts("Coordinated migration and postdeploy replay passed")
