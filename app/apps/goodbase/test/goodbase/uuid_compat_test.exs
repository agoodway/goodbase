defmodule GoodBase.UuidCompatTest do
  use ExUnit.Case, async: true

  unless Code.ensure_loaded?(GoodBase.UuidCompat) do
    Code.require_file("../../../../uuid_compat.exs", __DIR__)
  end

  alias GoodBase.UuidCompat

  test "stage and unstage leave unrelated releases untouched" do
    release = %{path: "/tmp/unused", applications: %{goodbase: [vsn: ~c"0.1.0", modules: []]}}
    assert UuidCompat.stage(release) == release
    assert UuidCompat.unstage(release) == release
  end

  test "stage strips UUID from :uuid 1.1.8 when paired with :elixir_uuid 1.2.1 and unstage removes ebin" do
    tmp =
      Path.join(System.tmp_dir!(), "goodbase_uuid_compat_#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(tmp) end)

    release = %{
      path: Path.join(tmp, "rel"),
      applications: %{
        uuid: [vsn: ~c"1.1.8", modules: [UUID], applications: [:kernel, :stdlib], path: ~c"/orig"],
        elixir_uuid: [vsn: ~c"1.2.1", modules: [UUID], applications: [:kernel, :stdlib]]
      }
    }

    staged = UuidCompat.stage(release)
    assert staged.applications.uuid[:modules] == []

    ebin = Path.join(to_string(staged.applications.uuid[:path]), "ebin")
    assert File.regular?(Path.join(ebin, "uuid.app"))
    assert String.to_charlist(ebin) in :code.get_path()

    assert {:ok, [{:application, :uuid, props}]} = :file.consult(Path.join(ebin, "uuid.app"))
    assert props[:modules] == []

    UuidCompat.unstage(staged)
    refute String.to_charlist(ebin) in :code.get_path()
  end

  test "stage refuses mismatched uuid versions" do
    release = %{
      path: "/tmp/unused",
      applications: %{
        uuid: [vsn: ~c"1.1.9", modules: [UUID]],
        elixir_uuid: [vsn: ~c"1.2.1", modules: [UUID]]
      }
    }

    assert_raise Mix.Error, ~r/Review UUID compatibility/, fn ->
      UuidCompat.stage(release)
    end
  end
end
