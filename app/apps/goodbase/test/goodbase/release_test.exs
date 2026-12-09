defmodule GoodBase.ReleaseTest do
  use ExUnit.Case, async: false

  alias GoodBase.Release

  test "migration_paths/1 lists goodbase's migrations first and skips apps without any" do
    goodbase = Path.join(:code.priv_dir(:goodbase), "repo/migrations")
    paths = Release.migration_paths(GoodBase.Repo)
    assert hd(paths) == goodbase

    Application.put_env(:phoenix_pubsub, :ecto_repos, [GoodBase.Repo])
    on_exit(fn -> Application.delete_env(:phoenix_pubsub, :ecto_repos) end)

    assert Release.migration_paths(GoodBase.Repo) == paths
  end

  test "migration_paths/1 is empty for a repo no app migrates" do
    assert Release.migration_paths(NotARepo) == []
  end
end
