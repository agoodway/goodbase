defmodule StorageTest do
  use ExUnit.Case
  alias GoodBase.Deploy.Runner
  @moduletag :tmp_dir
  setup %{tmp_dir: dir} do
    hash = String.duplicate("a", 64)

    t = %{
      environment: "production",
      app: "demo",
      provider: :ssh,
      revision: "abc",
      coordinator: {:local, dir},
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

  test "each environment needs its own directory", %{t: t} do
    assert {:ok, %{environment: "production"} = r} = Runner.deploy(Fake, t)
    assert {:error, :config} = Runner.deploy(Fake, %{t | environment: "staging"})
    assert {:ok, %{verified: true, deployment_id: id}} = Runner.current_status(Fake, t, true)
    assert id == r.deployment_id
  end

  test "stops when the current record changes underneath it", %{t: t, tmp_dir: dir} do
    assert {:error, :superseded} =
             Runner.deploy(Fake, %{
               t
               | respond: fn
                   :migrate, d ->
                     File.write!(dir <> "/current.json", "{}")
                     d

                   _, d ->
                     d
                 end
             })

    refute_receive {:rollout, _}
  end

  test "killed rollout reconciles the stored receipt without sending again", %{t: t} do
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

    target = %{
      t
      | respond: fn
          :status, {:ok, o} -> {:ok, Map.put(o, :rollout, :ok)}
          _, d -> d
        end
    }

    assert {:ok, ^r} = resume_once_unlocked(target, r.deployment_id)
    refute_receive {:rollout, _}
  end

  test "a lost or replaced record is never rebuilt", %{t: t, tmp_dir: dir} do
    assert {:ok, r} = Runner.deploy(Fake, t)
    assert_receive {:prepare, _}
    path = Path.join(dir, r.deployment_id <> ".json")
    original = JSON.decode!(File.read!(path))
    File.write!(path, JSON.encode!(Map.put(original, "build_id", "other")))
    assert {:error, :storage} = Runner.resume(Fake, t, r.deployment_id)
    File.rm!(path)
    assert {:error, :missing} = Runner.resume(Fake, t, r.deployment_id)
    refute_receive {:prepare, _}
  end

  # The lock helper exits shortly after its owner is killed.
  defp resume_once_unlocked(t, id, attempts \\ 50) do
    case Runner.resume(Fake, t, id) do
      {:error, :locked} when attempts > 0 ->
        Process.sleep(20)
        resume_once_unlocked(t, id, attempts - 1)

      result ->
        result
    end
  end
end
