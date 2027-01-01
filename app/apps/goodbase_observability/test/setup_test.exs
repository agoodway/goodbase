defmodule GoodBase.Observability.SetupTest do
  use GoodBase.DataCase, async: false

  alias GoodBase.Observability
  alias GoodBase.TestEnv
  alias Mix.Tasks.Goodbase.Observability.Setup

  @umbrella Path.expand("../../..", __DIR__)
  @readme Path.expand("../README.md", __DIR__)

  # Mirrors the order of the real config/config.exs around the product's files.
  @config_exs """
  import Config
  config :goodbase_observability, GoodBase.Observability, enabled: false
  if File.exists?(Path.expand("user_app.exs", __DIR__)), do: import_config("user_app.exs")
  if File.exists?(Path.expand("user_app.dev.exs", __DIR__)), do: import_config("user_app.dev.exs")
  """

  @generated """
  import Config

  config :shop, ecto_repos: [GoodBase.Repo]
  """

  setup do
    root =
      Path.join(System.tmp_dir!(), "observability-setup-#{System.unique_integer([:positive])}")

    bin = Path.join(root, "bin")

    for app <- ~w(goodbase goodbase_web goodbase_cdc goodbase_observability shop),
        do: write(root, "apps/#{app}/mix.exs", "")

    File.cp!(Path.join(@umbrella, "umbrella_apps.exs"), Path.join(root, "umbrella_apps.exs"))
    write(root, "config/config.exs", @config_exs)
    # Stands in for the child `mix` that finishes setup in the product's selection.
    write(
      root,
      "bin/mix",
      "#!/bin/sh\necho \"$* GOODBASE_APPS=${GOODBASE_APPS-unset}\" >> #{root}/mix.log\n"
    )

    File.chmod!(Path.join(bin, "mix"), 0o755)

    path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> path)
    cwd = File.cwd!()
    env = Mix.env()
    shell = Mix.shell()
    level = Logger.level()

    on_exit(fn ->
      System.put_env("PATH", path)
      File.cd!(cwd)
      Mix.env(env)
      Mix.shell(shell)
      Logger.configure(level: level)
      File.rm_rf!(root)
    end)

    File.cd!(root)
    Mix.env(:dev)
    Mix.shell(Mix.Shell.Process)
    TestEnv.put_env_on_exit(:goodbase_observability, Observability, enabled: false)
    TestEnv.put_env_on_exit(:goodbase, :extra_plugins, [])
    # A product called shop could run exactly the apps the fixture selects, and
    # setup would then finish here instead of calling the stand-in mix.
    TestEnv.put_env_on_exit(:goodbase, :active_apps, [:goodbase, :goodbase_web])
    %{root: root}
  end

  test "a fresh product gets the README's lines, and a second run keeps its target", ctx do
    write(ctx.root, "config/user_app.exs", @generated)
    Setup.run([])

    assert read(ctx.root, "user_apps.exs") == "[include: [:goodbase_observability]]\n"
    config = read(ctx.root, "config/user_app.exs")
    [_, id, epoch] = Regex.run(~r/target_id: "(.+)",\n\s+epoch: "(.+)"/, config)
    assert {:ok, ^id} = Ecto.UUID.cast(id)
    assert id != epoch

    assert config ==
             @generated <>
               "\n" <> String.replace_prefix(readme_lines(id, epoch), "import Config\n\n", "")

    assert read(ctx.root, "mix.log") ==
             "goodbase.observability.setup --continued GOODBASE_APPS=unset\n"

    assert output() =~ "selected :goodbase_observability"

    # The second run sees the settings the first one wrote, as a new VM would.
    TestEnv.put_env_on_exit(:goodbase_observability, Observability,
      enabled: true,
      target_id: id,
      epoch: epoch
    )

    TestEnv.put_env_on_exit(:goodbase, :extra_plugins,
      observability: %{id: "goodbase.observability"}
    )

    Setup.run([])
    assert read(ctx.root, "config/user_app.exs") == config
    assert read(ctx.root, "user_apps.exs") == "[include: [:goodbase_observability]]\n"
    second = output()
    assert second =~ "already selects :goodbase_observability"
    assert second =~ "already admits the plugin and collects in :dev"
    assert second =~ "target_id #{id}, epoch #{epoch}"
  end

  test "a product without config/user_app.exs gets exactly the README's file", ctx do
    Setup.run([])
    config = read(ctx.root, "config/user_app.exs")
    [_, id, epoch] = Regex.run(~r/target_id: "(.+)",\n\s+epoch: "(.+)"/, config)
    assert config == readme_lines(id, epoch)
  end

  test "an include list keeps its comments and other apps", ctx do
    write(ctx.root, "user_apps.exs", "# Change data capture\n[include: [:goodbase_cdc]]\n")
    Setup.run([])

    assert read(ctx.root, "user_apps.exs") ==
             "# Change data capture\n[include: [:goodbase_cdc, :goodbase_observability]]\n"
  end

  test "a file that only excludes apps gains an include list", ctx do
    write(ctx.root, "user_apps.exs", "[exclude: [:shop]]\n")
    Setup.run([])

    assert read(ctx.root, "user_apps.exs") ==
             "[exclude: [:shop], include: [:goodbase_observability]]\n"
  end

  test "an include list beside an exclude list gains the app", ctx do
    write(ctx.root, "user_apps.exs", "[include: [:goodbase_cdc], exclude: [:shop]]\n")
    Setup.run([])

    assert read(ctx.root, "user_apps.exs") ==
             "[include: [:goodbase_cdc, :goodbase_observability], exclude: [:shop]]\n"
  end

  test "a file that excludes Observability is left alone", ctx do
    source = "[exclude: [:goodbase_observability]]\n"
    write(ctx.root, "user_apps.exs", source)

    error = assert_raise Mix.Error, fn -> Setup.run([]) end
    assert error.message =~ "Remove it from :exclude"
    assert read(ctx.root, "user_apps.exs") == source
    refute File.exists?(Path.join(ctx.root, "config/user_app.exs"))
  end

  test "a computed selection is left alone and the replacement is printed", ctx do
    source = "apps = [:goodbase_cdc]\n[include: apps]\n"
    write(ctx.root, "user_apps.exs", source)

    error = assert_raise Mix.Error, fn -> Setup.run([]) end
    assert error.message =~ "app/user_apps.exs isn't a plain keyword list"

    assert error.message =~
             "[only: [:goodbase, :goodbase_cdc, :goodbase_web, :shop, :goodbase_observability]]"

    assert read(ctx.root, "user_apps.exs") == source
    refute File.exists?(Path.join(ctx.root, "config/user_app.exs"))
  end

  test "a later file that turns collection off restores config/user_app.exs", ctx do
    write(ctx.root, "config/user_app.exs", @generated)

    write(
      ctx.root,
      "config/user_app.dev.exs",
      "import Config\nconfig :goodbase_observability, GoodBase.Observability, enabled: false\n"
    )

    error = assert_raise Mix.Error, fn -> Setup.run([]) end
    assert error.message =~ "app/config/user_app.dev.exs, overrides enabled"
    assert error.message =~ "if config_env() == :dev do"
    assert read(ctx.root, "config/user_app.exs") == @generated
  end

  test "a schema of another target is refused before any file changes", ctx do
    {other, epoch} = {Ecto.UUID.generate(), Ecto.UUID.generate()}
    pin(other, epoch)
    write(ctx.root, "config/user_app.exs", @generated)

    error = assert_raise Mix.Error, fn -> Setup.run([]) end
    assert error.message =~ "belongs to another target"
    assert error.message =~ "target_id #{other} and epoch #{epoch}"
    assert read(ctx.root, "config/user_app.exs") == @generated
    refute File.exists?(Path.join(ctx.root, "user_apps.exs"))
  end

  test "a storage setting Storage.config/0 rejects stops setup before any file changes", ctx do
    for {storage, url} <- [{"garbage", nil}, {:garbage, nil}, {"pool", "postgres://example/db"}] do
      TestEnv.put_env_on_exit(:goodbase_observability, Observability,
        enabled: false,
        storage: storage
      )

      repo = if url, do: [url: url], else: []
      TestEnv.put_env_on_exit(:goodbase_observability, Observability.Repo, repo)
      {:error, %{message: message}} = Observability.Storage.config()

      error = assert_raise Mix.Error, fn -> Setup.run([]) end
      assert error.message == message
      refute File.exists?(Path.join(ctx.root, "user_apps.exs"))
      refute File.exists?(Path.join(ctx.root, "config/user_app.exs"))
    end
  end

  test "half a target is refused", ctx do
    TestEnv.put_env_on_exit(:goodbase_observability, Observability,
      target_id: Ecto.UUID.generate()
    )

    error = assert_raise Mix.Error, fn -> Setup.run([]) end
    assert error.message =~ "Only one of target_id and epoch"
    refute File.exists?(Path.join(ctx.root, "user_apps.exs"))
  end

  defp readme_lines(id, epoch) do
    [_, block] = Regex.run(~r/```elixir\n(.*?)```/s, File.read!(@readme))
    block |> String.replace("TARGET-UUID", id) |> String.replace("EPOCH-UUID", epoch)
  end

  defp pin(id, epoch) do
    Repo.query!("CREATE SCHEMA goodbase_observability")

    Repo.query!(
      "COMMENT ON SCHEMA goodbase_observability IS 'goodbase_observability:#{id}:#{epoch}'"
    )
  end

  defp output(acc \\ []) do
    receive do
      {:mix_shell, :info, [line]} -> output([line | acc])
    after
      0 -> acc |> Enum.reverse() |> Enum.join("\n")
    end
  end

  defp write(root, path, content) do
    path = Path.join(root, path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp read(root, path), do: File.read!(Path.join(root, path))
end
