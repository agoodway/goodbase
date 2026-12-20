defmodule GoodBase.Runtime.Local.EndpointTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias GoodBase.Runtime.Local.Endpoint

  @moduletag skip: :os.type() != {:unix, :linux}

  @tag :tmp_dir
  test "a missing mkdir is diagnosed and the next boot can retry", %{tmp_dir: dir} do
    digest = Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)
    identity = %{worktree_id: "wt_" <> digest, runtime_id: "ri_" <> binary_part(digest, 0, 32)}
    path = System.fetch_env!("PATH")

    try do
      System.put_env("PATH", dir)
      log = capture_log(fn -> assert {:error, :unsafe_endpoint} = Endpoint.open(identity) end)
      assert log =~ "requires mkdir on PATH"
    after
      System.put_env("PATH", path)
    end

    assert {:ok, endpoint} = Endpoint.open(identity)
    assert :ok = Endpoint.close(endpoint)
    File.rmdir!(Path.dirname(endpoint.path))
  end
end
