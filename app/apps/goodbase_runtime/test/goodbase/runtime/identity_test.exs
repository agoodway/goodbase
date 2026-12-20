defmodule GoodBase.Runtime.IdentityTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Contract.Fields
  alias GoodBase.Runtime.Identity

  @app Path.expand("../../../../..", __DIR__)

  test "identity is scoped to the physical umbrella and rotates with its owner" do
    assert {:error, :disabled} = Identity.current(__MODULE__)
    opts = [name: __MODULE__, app_dir: @app]
    before = System.monotonic_time(:millisecond)
    start_supervised!({Identity, opts})
    assert {:ok, first} = Identity.current(__MODULE__)
    assert first.worktree_id == "wt_" <> Base.encode16(:crypto.hash(:sha256, @app), case: :lower)
    assert Fields.id?(:runtime, first.runtime_id)
    assert Fields.timestamp?(first.started_at)
    assert first.started_mono_ms >= before
    assert first.environment == "dev"
    assert first.build_id == nil
    assert map_size(first) == 6
    assert {:ok, ^first} = Identity.current(__MODULE__)

    stop_supervised!(Identity)
    assert {:error, :disabled} = Identity.current(__MODULE__)
    start_supervised!({Identity, opts})
    assert {:ok, second} = Identity.current(__MODULE__)
    assert first.runtime_id != second.runtime_id
    assert first.worktree_id == second.worktree_id
  end

  @tag :tmp_dir
  test "both umbrella markers are required", %{tmp_dir: dir} do
    on_exit(fn -> File.rm_rf!(dir) end)
    File.touch!(Path.join(dir, "mix.exs"))
    assert {:error, _} = start_supervised({Identity, name: __MODULE__, app_dir: dir})
    assert {:error, :disabled} = Identity.current(__MODULE__)
  end
end
