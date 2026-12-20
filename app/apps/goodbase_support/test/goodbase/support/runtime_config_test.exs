defmodule GoodBase.Support.RuntimeConfigTest do
  use ExUnit.Case, async: false

  @runtime_config Path.expand("../../../../../config/runtime.exs", __DIR__)
  @env_vars ~w(
    SUPPORT_ADMIN_ALERT_EMAIL
    SUPPORT_BOT_ENABLED
    XAI_API_KEY
    DATABASE_URL
    SECRET_KEY_BASE
    MAILER_ADAPTER
    SMTP_HOST
    GA_API_KEY_SECRET
  )

  setup_all do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "goodbase_support_runtime_cfg_#{System.unique_integer([:positive])}"
      )

    config_dir = Path.join(tmp_dir, "config")
    File.mkdir_p!(config_dir)
    isolated_runtime = Path.join(config_dir, "runtime.exs")
    File.cp!(@runtime_config, isolated_runtime)

    on_exit(fn -> File.rm_rf!(tmp_dir) end)
    {:ok, runtime_config: isolated_runtime}
  end

  setup %{runtime_config: runtime_config} do
    GoodBase.TestEnv.put_env_on_exit(:goodbase, :active_apps, [])
    Process.put(:isolated_runtime_config, runtime_config)
    original_env = Map.new(@env_vars, &{&1, System.get_env(&1)})
    original_responder = Application.get_env(:goodbase_support, :responder)

    on_exit(fn ->
      Enum.each(original_env, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)

      if is_nil(original_responder) do
        Application.delete_env(:goodbase_support, :responder)
      else
        Application.put_env(:goodbase_support, :responder, original_responder)
      end
    end)

    Enum.each(
      ~w(SUPPORT_ADMIN_ALERT_EMAIL SUPPORT_BOT_ENABLED XAI_API_KEY),
      &System.delete_env/1
    )

    :ok
  end

  test "leaves support config unset when env vars are omitted" do
    assert support_config(:dev) == nil
  end

  test "reads SUPPORT_ADMIN_ALERT_EMAIL, SUPPORT_BOT_ENABLED, and XAI_API_KEY" do
    System.put_env("SUPPORT_ADMIN_ALERT_EMAIL", "ops@example.com")
    System.put_env("SUPPORT_BOT_ENABLED", "true")
    System.put_env("XAI_API_KEY", "xai-test-key")

    cfg = support_config(:dev)
    assert cfg[:admin_alert_email] == "ops@example.com"
    assert cfg[:bot_enabled] == true
    assert cfg[:responder][:api_key] == "xai-test-key"
  end

  test "SUPPORT_BOT_ENABLED=false disables the bot and invalid values raise" do
    System.put_env("SUPPORT_BOT_ENABLED", "false")
    assert support_config(:dev)[:bot_enabled] == false

    System.put_env("SUPPORT_BOT_ENABLED", "maybe")

    assert_raise ArgumentError, ~r/SUPPORT_BOT_ENABLED must be true or false/, fn ->
      support_config(:dev)
    end
  end

  test "prod raises when Grok bot is enabled without XAI_API_KEY" do
    put_prod_base_env()
    Application.put_env(:goodbase_support, :responder, module: GoodBase.Support.Responders.Grok)
    System.put_env("SUPPORT_BOT_ENABLED", "true")

    assert_raise RuntimeError, ~r/XAI_API_KEY is missing/, fn ->
      support_config(:prod)
    end
  end

  test "prod boots when Grok bot is enabled with XAI_API_KEY" do
    put_prod_base_env()
    Application.put_env(:goodbase_support, :responder, module: GoodBase.Support.Responders.Grok)
    System.put_env("SUPPORT_BOT_ENABLED", "true")
    System.put_env("XAI_API_KEY", "xai-prod-key")

    cfg = support_config(:prod)
    assert cfg[:bot_enabled] == true
    assert cfg[:responder][:api_key] == "xai-prod-key"
  end

  defp put_prod_base_env do
    System.put_env("DATABASE_URL", "ecto://postgres:postgres@localhost/goodbase_prod")
    System.put_env("SECRET_KEY_BASE", String.duplicate("a", 64))
    System.put_env("MAILER_ADAPTER", "smtp")
    System.put_env("SMTP_HOST", "smtp.example.com")
    System.put_env("GA_API_KEY_SECRET", String.duplicate("g", 64))
  end

  defp support_config(env) do
    {config, _imports} =
      Config.Reader.read_imports!(Process.get(:isolated_runtime_config), env: env, target: :host)

    Keyword.get(config, :goodbase_support)
  end
end
