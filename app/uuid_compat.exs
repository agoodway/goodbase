defmodule GoodBase.UuidCompat do
  @moduledoc """
  Resolves the compile-time and release-time collision between `:uuid` (`1.1.8`,
  pulled in by `tango`) and `:elixir_uuid` (`1.2.1`, pulled in by `ex_webrtc`).

  Both packages define `UUID.Mixfile` and the `UUID` module:
  - At compile time (`precompile/1`), `:uuid` is compiled in an isolated Mix
    invocation before `deps.loadpaths` so Mix's single-VM task deduplication
    does not skip it when `:elixir_uuid` compiles first.
  - At release assembly time (`stage/1` and `unstage/1`), both OTP application
    identities are preserved while only `:elixir_uuid` ships the `UUID` BEAM
    module so `systools` does not fail on duplicate modules.
  """

  @doc """
  Precompiles `:uuid` in an isolated Mix process whenever both `:uuid` and
  `:elixir_uuid` are present in the project's dependency tree.
  """
  @spec precompile(String.t()) :: :ok
  def precompile(root_dir) do
    if System.get_env("GOODBASE_UUID_PRECOMPILE") != "1" do
      apps = Enum.map(Mix.Dep.load_and_cache(), & &1.app)
      uuid_app = Path.join([Mix.Project.build_path(), "lib", "uuid", "ebin", "uuid.app"])

      if :uuid in apps and :elixir_uuid in apps and not File.exists?(uuid_app) do
        {_, 0} =
          System.cmd("mix", ["deps.compile", "uuid"],
            cd: root_dir,
            env: [{"MIX_ENV", to_string(Mix.env())}, {"GOODBASE_UUID_PRECOMPILE", "1"}],
            into: IO.stream()
          )
      end
    end

    :ok
  end

  @doc """
  Release step before `:assemble` that strips `UUID` from `:uuid`'s staged
  `.app` spec when both `:uuid 1.1.8` and `:elixir_uuid 1.2.1` are present.
  """
  @spec stage(map()) :: map()
  def stage(%{applications: %{uuid: old, elixir_uuid: new}} = release) do
    unless {old[:vsn], new[:vsn], old[:modules], new[:modules]} ==
             {~c"1.1.8", ~c"1.2.1", [UUID], [UUID]} do
      Mix.raise("Review UUID compatibility before assembling this dependency combination")
    end

    path = Path.join(release.path <> ".compat", "uuid")
    ebin = Path.join(path, "ebin")
    File.mkdir_p!(ebin)
    staged = Keyword.replace!(old, :modules, [])
    props = Keyword.drop(staged, [:path, :otp_app?, :mode])

    File.write!(
      Path.join(ebin, "uuid.app"),
      :io_lib.format(~c"~tp.~n", [{:application, :uuid, props}])
    )

    # systools reads non-OTP application metadata from the VM code path.
    true = Code.prepend_path(ebin)
    put_in(release.applications.uuid, Keyword.put(staged, :path, String.to_charlist(path)))
  end

  def stage(release), do: release

  @doc """
  Release step after `:assemble` that removes the temporary staged `:uuid` ebin
  directory from the VM code path.
  """
  @spec unstage(map()) :: map()
  def unstage(%{applications: %{uuid: old, elixir_uuid: _}} = release) do
    Code.delete_path(Path.join(old[:path], "ebin"))
    release
  end

  def unstage(release), do: release
end
