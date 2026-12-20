defmodule StorageTest do
  use ExUnit.Case
  alias GoodBase.Deploy.Runner
  @moduletag :tmp_dir
  setup %{tmp_dir: dir} do
    path = System.fetch_env!("PATH")

    values = %{
      "PATH" => dir <> ":" <> path,
      "GITHUB_ACTIONS" => "true",
      "GITHUB_WORKFLOW_REF" => "demo/repo/.github/workflows/deploy.yml@refs/heads/main",
      "GITHUB_RUN_NUMBER" => "42",
      "GITHUB_RUN_ID" => "123",
      "GITHUB_RUN_ATTEMPT" => "1",
      "GOODBASE_DEPLOY_ENVIRONMENT" => "production"
    }

    old = Map.new(values, fn {k, _} -> {k, System.get_env(k)} end)

    on_exit(fn ->
      for {k, v} <- old, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
    end)

    File.cp!("test/support/aws", dir <> "/aws")
    System.put_env(values)
    assert System.find_executable("aws") == dir <> "/aws"
    hash = String.duplicate("a", 64)

    t = %{
      environment: "production",
      app: "demo",
      provider: :ssh,
      revision: "abc",
      coordinator: {:github, values["GITHUB_WORKFLOW_REF"], "demo-bucket"},
      owner: self(),
      respond: fn _, d -> d end,
      artifact: %{
        image: "registry/demo@sha256:" <> hash,
        digest: "sha256:" <> hash,
        build_id: "build",
        revision: "abc",
        migration_plan_digest: hash,
        plugin_fingerprint: hash
      }
    }

    %{t: t}
  end

  test "cancelled run reuses stored image, explicit resume preserves generation and counter cannot rewind",
       %{t: t} do
    assert {:error, :blocked} =
             Runner.deploy(Fake, %{
               t
               | respond: fn
                   :postdeploy, _ -> {:error, :blocked}
                   _, d -> d
                 end
             })

    assert_receive {:postdeploy, r}
    assert_receive {:prepare, _}
    assert r.generation == 42
    assert {:error, :locked} = Runner.deploy(Fake, t)
    System.put_env("GITHUB_RUN_ATTEMPT", "2")
    assert {:ok, ^r} = Runner.deploy(Fake, %{t | artifact: %{}})
    refute_receive {:prepare, _}
    System.put_env("GITHUB_RUN_NUMBER", "43")
    System.put_env("GITHUB_RUN_ID", "124")
    assert {:ok, ^r} = Runner.resume(Fake, t, r.deployment_id)
    System.put_env("GITHUB_RUN_NUMBER", "42")
    assert {:error, :superseded} = Runner.deploy(Fake, t)
  end

  test "production requires protected workflow and refuses lost CAS", %{t: t, tmp_dir: dir} do
    System.delete_env("GITHUB_ACTIONS")
    assert {:error, :config} = Runner.deploy(Fake, t)
    System.put_env("GITHUB_ACTIONS", "true")

    assert {:error, :superseded} =
             Runner.deploy(Fake, %{
               t
               | respond: fn
                   :migrate, d ->
                     File.write!(dir <> "/production/current.json", "{}")
                     d

                   _, d ->
                     d
                 end
             })

    refute_receive {:rollout, _}
  end

  test "cancelled rollout reconciles the stored receipt without sending again", %{t: t} do
    {pid, ref} =
      spawn_monitor(fn ->
        Runner.deploy(Fake, %{
          t
          | respond: fn
              :rollout, _ -> Process.sleep(:infinity)
              _, d -> d
            end
        })
      end)

    assert_receive {:rollout, r}, 5000
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    System.put_env("GITHUB_RUN_ATTEMPT", "2")

    assert {:ok, ^r} =
             Runner.deploy(Fake, %{
               t
               | respond: fn
                   :status, {:ok, o} -> {:ok, Map.put(o, :rollout, :ok)}
                   _, d -> d
                 end
             })

    refute_receive {:rollout, _}
  end

  test "lost or replaced intent never causes a second prepare or mutation", %{t: t, tmp_dir: dir} do
    assert {:ok, r} = Runner.deploy(Fake, t)
    assert_receive {:prepare, _}
    path = dir <> "/production/" <> r.deployment_id <> ".json"
    original = JSON.decode!(File.read!(path))
    System.put_env("GITHUB_RUN_ATTEMPT", "2")
    File.write!(path, JSON.encode!(Map.put(original, "build_id", "other")))
    assert {:error, :storage} = Runner.deploy(Fake, t)
    System.put_env("GITHUB_RUN_ATTEMPT", "3")
    File.rm!(path)
    assert {:error, :missing} = Runner.deploy(Fake, t)
    refute_receive {:prepare, _}
  end

  test "a disconnected runner cannot continue after a newer dispatch", %{t: t} do
    task =
      Task.async(fn ->
        Runner.deploy(Fake, %{
          t
          | respond: fn
              :migrate, d ->
                receive do
                  :reconnect -> d
                end

              _, d ->
                d
            end
        })
      end)

    assert_receive {:migrate, old}, 5000
    System.put_env("GITHUB_RUN_NUMBER", "43")
    System.put_env("GITHUB_RUN_ID", "124")
    assert {:ok, %{generation: 43}} = Runner.deploy(Fake, t)
    send(task.pid, :reconnect)
    assert {:error, :superseded} = Task.await(task)
    refute_receive {:rollout, ^old}
  end
end
