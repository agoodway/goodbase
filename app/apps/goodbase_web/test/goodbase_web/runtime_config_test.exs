defmodule GoodBaseWeb.RuntimeConfigTest do
  use ExUnit.Case, async: false

  @runtime_config Path.expand("../../../../config/runtime.exs", __DIR__)
  @env_vars ~w(PHX_HOST PHX_SCHEME PHX_URL_PORT PORT DEBUG_LOG_ENABLED DEBUG_LOG_RETENTION_DAYS TELEMETRY_ENABLED DATABASE_URL MCP_ALLOWED_HOSTS MCP_ALLOWED_ORIGINS OAUTH_INTROSPECTION_CLIENT_ID OAUTH_INTROSPECTION_CLIENT_SECRET SECRET_KEY_BASE)

  setup do
    original = Map.new(@env_vars, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(original, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end)
  end

  test "PHX_HOST builds https absolute URLs without localhost" do
    System.put_env("PHX_HOST", "demo.example.com")
    System.put_env("PHX_SCHEME", "https")
    System.put_env("PHX_URL_PORT", "443")
    System.delete_env("PORT")

    {config, _imports} = Config.Reader.read_imports!(@runtime_config, env: :dev, target: :host)

    url = get_in(config, [:goodbase_web, GoodBaseWeb.Endpoint, :url])
    assert url[:host] == "demo.example.com"
    assert url[:scheme] == "https"
    assert url[:port] == 443
    assert get_in(config, [:goodbase, GoodBase.Oauth, :issuer]) == "https://demo.example.com"
  end

  test "without PHX_HOST, URLs stay on localhost and the HTTP port" do
    System.delete_env("PHX_HOST")
    System.put_env("PORT", "4010")

    {config, _imports} = Config.Reader.read_imports!(@runtime_config, env: :dev, target: :host)

    url = get_in(config, [:goodbase_web, GoodBaseWeb.Endpoint, :url])
    assert url[:host] == "localhost"
    assert url[:scheme] == "http"
    assert url[:port] == 4010
  end

  describe "MCP allow lists" do
    test "an unset or blank MCP_ALLOWED_HOSTS allows any host" do
      System.delete_env("MCP_ALLOWED_HOSTS")
      assert mcp_config()[:allowed_hosts] == :any

      System.put_env("MCP_ALLOWED_HOSTS", " ")
      assert mcp_config()[:allowed_hosts] == :any
    end

    test "MCP_ALLOWED_HOSTS is split, trimmed, and drops blank entries" do
      System.put_env("MCP_ALLOWED_HOSTS", "a.example, ,b.example")
      assert mcp_config()[:allowed_hosts] == ["a.example", "b.example"]
    end

    test "MCP_ALLOWED_ORIGINS is empty when unset or blank, and drops blank entries" do
      System.delete_env("MCP_ALLOWED_ORIGINS")
      assert mcp_config()[:allowed_origins] == []

      System.put_env("MCP_ALLOWED_ORIGINS", " ")
      assert mcp_config()[:allowed_origins] == []

      System.put_env("MCP_ALLOWED_ORIGINS", "https://a.example, ,https://b.example")
      assert mcp_config()[:allowed_origins] == ["https://a.example", "https://b.example"]
    end
  end

  describe "OAuth introspection client" do
    test "the credentials are read in dev, and dev does not require them" do
      System.put_env("OAUTH_INTROSPECTION_CLIENT_ID", "8b1f0c3e-6a51-4c4f-9a49-2f8d6e3f1a77")
      System.put_env("OAUTH_INTROSPECTION_CLIENT_SECRET", "s3cret")

      oauth = oauth_config(:dev)
      assert oauth[:introspection_client_id] == "8b1f0c3e-6a51-4c4f-9a49-2f8d6e3f1a77"
      assert oauth[:introspection_client_secret] == "s3cret"
      refute oauth[:require_introspection_client]
    end

    test "prod requires them" do
      System.put_env("DATABASE_URL", "ecto://postgres:postgres@localhost/goodbase_prod")
      System.put_env("SECRET_KEY_BASE", String.duplicate("k", 64))

      assert oauth_config(:prod)[:require_introspection_client] == true
    end
  end

  describe "DATABASE_URL" do
    test "in dev, DATABASE_URL sets the database the Repo connects to" do
      System.put_env("DATABASE_URL", "ecto://postgres:postgres@localhost/goodbase_other")
      assert repo_config(:dev)[:url] == "ecto://postgres:postgres@localhost/goodbase_other"
    end

    test "in dev, an empty DATABASE_URL leaves the compile-time database" do
      System.put_env("DATABASE_URL", "")
      refute Keyword.has_key?(repo_config(:dev) || [], :url)
    end

    test "in test, DATABASE_URL is ignored so the suite keeps its own database" do
      System.put_env("DATABASE_URL", "ecto://postgres:postgres@localhost/goodbase_other")
      refute Keyword.has_key?(repo_config(:test) || [], :url)
    end
  end

  describe "debug log settings" do
    setup do
      System.delete_env("DEBUG_LOG_ENABLED")
      System.delete_env("DEBUG_LOG_RETENTION_DAYS")
    end

    test "DEBUG_LOG_ENABLED=false turns capture off" do
      System.put_env("DEBUG_LOG_ENABLED", "false")
      assert debug_log_config()[:enabled] == false
    end

    test "DEBUG_LOG_ENABLED=true turns capture on" do
      System.put_env("DEBUG_LOG_ENABLED", "true")
      assert debug_log_config()[:enabled] == true
    end

    test "a DEBUG_LOG_ENABLED that is not true or false raises" do
      System.put_env("DEBUG_LOG_ENABLED", "maybe")

      assert_raise ArgumentError, ~r/DEBUG_LOG_ENABLED must be true or false/, fn ->
        debug_log_config()
      end
    end

    test "DEBUG_LOG_RETENTION_DAYS sets the retention period" do
      System.put_env("DEBUG_LOG_RETENTION_DAYS", "7")
      assert debug_log_config()[:retention_days] == 7
    end

    test "a DEBUG_LOG_RETENTION_DAYS that is not a positive whole number raises" do
      for bad <- ["0", "-3", "1.5", "soon"] do
        System.put_env("DEBUG_LOG_RETENTION_DAYS", bad)
        assert_raise ArgumentError, ~r/DEBUG_LOG_RETENTION_DAYS/, fn -> debug_log_config() end
      end
    end

    test "with neither set, enabled is left to compile-time config and retention is 30 days" do
      config = debug_log_config()
      refute Keyword.has_key?(config, :enabled)
      assert config[:retention_days] == 30
    end
  end

  describe "telemetry flag" do
    setup do
      System.delete_env("TELEMETRY_ENABLED")
    end

    test "TELEMETRY_ENABLED=false turns metrics off" do
      System.put_env("TELEMETRY_ENABLED", "false")
      assert telemetry_config()[:enabled] == false
    end

    test "TELEMETRY_ENABLED=true turns metrics on" do
      System.put_env("TELEMETRY_ENABLED", "true")
      assert telemetry_config()[:enabled] == true
    end

    test "a TELEMETRY_ENABLED that is not true or false raises" do
      System.put_env("TELEMETRY_ENABLED", "maybe")

      assert_raise ArgumentError, ~r/TELEMETRY_ENABLED must be true or false/, fn ->
        telemetry_config()
      end
    end

    test "unset, the flag is left to compile-time config" do
      assert telemetry_config() == nil
    end
  end

  defp repo_config(env) do
    {config, _imports} = Config.Reader.read_imports!(@runtime_config, env: env, target: :host)
    get_in(config, [:goodbase, GoodBase.Repo])
  end

  defp telemetry_config do
    {config, _imports} = Config.Reader.read_imports!(@runtime_config, env: :dev, target: :host)
    get_in(config, [:goodbase_web, GoodBaseWeb.Telemetry])
  end

  defp debug_log_config do
    {config, _imports} = Config.Reader.read_imports!(@runtime_config, env: :dev, target: :host)
    get_in(config, [:goodbase, GoodBase.DebugLog])
  end

  defp mcp_config do
    {config, _imports} = Config.Reader.read_imports!(@runtime_config, env: :dev, target: :host)
    get_in(config, [:goodbase, GoodBase.MCP])
  end

  defp oauth_config(env) do
    {config, _imports} = Config.Reader.read_imports!(@runtime_config, env: env, target: :host)
    get_in(config, [:goodbase, GoodBase.Oauth])
  end
end
