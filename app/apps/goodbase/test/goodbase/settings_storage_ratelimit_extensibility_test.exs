defmodule GoodBase.PlatformExtensionsTest do
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures
  alias GoodBase.Accounts.Scope
  alias GoodBase.{Audit, Caches, RateLimit, Settings, Storage, TestEnv}
  alias GoodBase.Settings.Cache
  alias GoodBase.Settings.Setting
  alias GoodBase.Storage.{Adapter, Config}

  defmodule Capture do
    def enabled?, do: true
    def mode, do: :sync

    def deliver(entry) do
      send(self(), {:audit, entry})
      :ok
    end
  end

  defmodule PrivateSettings do
    def key, do: "private"
    def name, do: "Private"

    def settings,
      do: [%Setting{key: "private:pin", type: :secret, label: "Pin", default: "initial"}]
  end

  defmodule Bucket do
    use GoodBase.Storage.Uploader
    @impl true
    def key, do: "documents"
    def bucket, do: "private-documents"
  end

  defmodule Quota do
    def before_upload(_, Bucket, %{byte_size: size}) when size > 1, do: {:error, :quota}
    def before_upload(_, Bucket, _), do: :ok

    def after_confirm(_, file) do
      send(self(), {:confirmed, file.id})
      :ok
    end
  end

  def resolve(:export, "team", %{tier: :paid}), do: {:ok, {2, 60_000}}
  def resolve(_, _, _), do: :default

  def put(config, key, data), do: {:ok, %{bucket: config.bucket, key: key, data: data}}

  def get(_, _), do: {:ok, "x"}
  def delete(_, _), do: :ok
  def test_connection(_), do: :ok
  def presign_put(_, _, _), do: {:ok, "https://example.test/put"}
  def presign_get(_, _, _), do: {:ok, "https://example.test/get"}

  test "updates and resets never expose secret values through audit or cache inspection" do
    scope = Scope.for_user(superadmin_fixture())
    TestEnv.put_env_on_exit(:goodbase, Settings, sources: [PrivateSettings])
    TestEnv.put_env_on_exit(:goodbase, Audit, sinks: [Capture])
    on_exit(fn -> Cache.delete("private:pin") end)
    assert :ok = Settings.put("private:pin", "replacement", scope)

    assert_received {:audit,
                     %{
                       "action" => "setting.updated",
                       "metadata" => %{"old" => "[REDACTED]", "new" => "[REDACTED]"}
                     }}

    assert {:ok, %{redacted?: true}} = Caches.inspect_entry(scope, "settings", "private:pin")
    assert :ok = Settings.reset("private:pin", scope)

    assert_received {:audit,
                     %{
                       "action" => "setting.reset",
                       "metadata" => %{"old" => "[REDACTED]", "new" => "[REDACTED]"}
                     }}
  end

  setup do
    for key <- [Storage, RateLimit] do
      old = Application.fetch_env!(:goodbase, key)
      on_exit(fn -> Application.put_env(:goodbase, key, old) end)
    end

    :ok
  end

  test "typed values reject malformed input and mask secrets" do
    setting = %Setting{key: "app:ratio", label: "Ratio", type: :float, default: 0.0, min: 0}
    assert {:ok, 0.25} = Setting.cast(setting, "0.25")
    assert {:error, _} = Setting.cast(setting, "-1")
    assert {:ok, %{"a" => 1}} = Setting.cast(%{setting | type: :json}, ~s({"a":1}))
    assert {:error, _} = Setting.cast(%{setting | type: :json}, "{")
    assert {:ok, "a\nb"} = Setting.cast(%{setting | type: :textarea}, "a\nb")
    assert Setting.redacted?(%{setting | type: :secret})
    assert Setting.redacted?(Map.put(setting, :redact, true))
    assert {_, _} = Settings.Sources.Storage.header_action_component()
  end

  test "a custom bucket is editable and resolves per request" do
    Application.put_env(:goodbase, RateLimit,
      enabled: true,
      buckets: [
        export: [limit: 1, window_seconds: 60],
        hidden: [limit: 2, scale: 500, configurable: false]
      ],
      limit_resolver: {__MODULE__, :resolve}
    )

    assert Settings.get("rate_limit:export_limit") == 1
    assert :error = Settings.Catalog.fetch("rate_limit:hidden_limit")
    RateLimit.reset()
    assert {:allow, 1} = RateLimit.check(:export, "team")
    assert {:allow, 2} = RateLimit.check(:export, "team", context: %{tier: :paid})
    assert {:deny, _} = RateLimit.check(:export, "team")
  end

  test "custom backends and quotas apply before writing" do
    Application.put_env(:goodbase, Storage,
      provider: "test",
      custom_backends: %{"test" => __MODULE__},
      uploaders: [Bucket],
      hooks: [Quota]
    )

    assert :ok = Storage.Catalog.validate!()

    assert {:ok, %{bucket: "private-documents", data: "hi"}} =
             Adapter.put_binary(%Config{provider: "test", bucket: Bucket.bucket()}, "file", "hi")

    assert {:error, :quota} =
             Storage.upload_unscoped_file(Bucket, %{filename: "hello.txt", binary: "hi"})

    assert {:ok, %{bucket: "private-documents", storage_provider: "test", id: id} = file} =
             Storage.upload_unscoped_file(Bucket, %{filename: "hello.txt", binary: "x"})

    assert_received {:confirmed, ^id}
    assert {:ok, "https://example.test/get"} = Storage.signed_url(file)
  end
end
