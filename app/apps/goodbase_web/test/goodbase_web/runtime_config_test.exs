defmodule GoodBaseWeb.RuntimeConfigTest do
  use ExUnit.Case, async: false

  @runtime_config Path.expand("../../../../config/runtime.exs", __DIR__)
  @env_vars ~w(BRANCH_DB PHX_HOST PHX_SCHEME PHX_URL_PORT PHX_SERVER PORT AUTH_MAGIC_LINK_ENABLED AUTH_PASSWORD_ENABLED AUTH_REGISTRATION_ENABLED AUTH_REQUIRE_EMAIL_CONFIRMATION DEBUG_LOG_ENABLED DEBUG_LOG_RETENTION_DAYS TELEMETRY_ENABLED RATE_LIMIT_ENABLED DATABASE_URL MCP_ALLOWED_HOSTS MCP_ALLOWED_ORIGINS OAUTH_INTROSPECTION_CLIENT_ID OAUTH_INTROSPECTION_CLIENT_SECRET OAUTH_EXTRA_DCR_REDIRECTS OAUTH_DCR_ALLOW_ANY_HTTPS SECRET_KEY_BASE MAILER_ADAPTER MAIL_FROM MAIL_FROM_NAME SMTP_HOST SMTP_PORT SMTP_USERNAME SMTP_PASSWORD SMTP_SSL SMTP_TLS MAILER_API_KEY MAILER_DOMAIN MAILER_BASE_URL DNS_CLUSTER_QUERY CLUSTER_TRUSTED_SUFFIXES GA_API_KEY_SECRET)

  setup_all do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "goodbase_web_runtime_cfg_#{System.unique_integer([:positive])}"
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

    {config, _imports} = read_runtime_config(:dev)

    url = get_in(config, [:goodbase_web, GoodBaseWeb.Endpoint, :url])
    assert url[:host] == "demo.example.com"
    assert url[:scheme] == "https"
    assert url[:port] == 443
    assert get_in(config, [:goodbase, GoodBase.Oauth, :issuer]) == "https://demo.example.com"
  end

  test "without PHX_HOST, URLs stay on localhost and the HTTP port" do
    System.delete_env("PHX_HOST")
    System.put_env("PORT", "4010")

    {config, _imports} = read_runtime_config(:dev)

    url = get_in(config, [:goodbase_web, GoodBaseWeb.Endpoint, :url])
    assert url[:host] == "localhost"
    assert url[:scheme] == "http"
    assert url[:port] == 4010
  end

  test "PHX_SERVER enables Endpoint server: true and prod PHX_HOST sets https URL" do
    System.delete_env("PHX_SERVER")
    {dev_cfg, _} = read_runtime_config(:dev)
    refute get_in(dev_cfg, [:goodbase_web, GoodBaseWeb.Endpoint, :server])

    System.put_env("PHX_SERVER", "true")
    System.put_env("PHX_HOST", "mcp.acme.example")
    System.put_env("DATABASE_URL", "ecto://postgres:postgres@localhost/goodbase_prod")
    System.put_env("SECRET_KEY_BASE", String.duplicate("k", 64))
    System.put_env("MAILER_ADAPTER", "disabled")
    System.put_env("GA_API_KEY_SECRET", String.duplicate("g", 64))

    {prod_cfg, _} = read_runtime_config(:prod)
    endpoint = get_in(prod_cfg, [:goodbase_web, GoodBaseWeb.Endpoint])
    assert endpoint[:server] == true
    assert endpoint[:url] == [host: "mcp.acme.example", port: 443, scheme: "https"]
    assert get_in(prod_cfg, [:goodbase, GoodBase.Oauth, :issuer]) == "https://mcp.acme.example"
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

  describe "OAuth" do
    test "the introspection credentials are read in dev" do
      System.put_env("OAUTH_INTROSPECTION_CLIENT_ID", "8b1f0c3e-6a51-4c4f-9a49-2f8d6e3f1a77")
      System.put_env("OAUTH_INTROSPECTION_CLIENT_SECRET", "s3cret")

      oauth = oauth_config(:dev)
      assert oauth[:introspection_client_id] == "8b1f0c3e-6a51-4c4f-9a49-2f8d6e3f1a77"
      assert oauth[:introspection_client_secret] == "s3cret"
    end

    test "prod boots without the introspection credentials" do
      System.put_env("DATABASE_URL", "ecto://postgres:postgres@localhost/goodbase_prod")
      System.put_env("SECRET_KEY_BASE", String.duplicate("k", 64))
      System.put_env("MAILER_ADAPTER", "postmark")
      System.put_env("MAILER_API_KEY", "pm-key")
      System.delete_env("OAUTH_INTROSPECTION_CLIENT_ID")
      System.delete_env("OAUTH_INTROSPECTION_CLIENT_SECRET")
      System.put_env("GA_API_KEY_SECRET", String.duplicate("g", 64))

      oauth = oauth_config(:prod)
      assert oauth[:introspection_client_id] == nil
      refute Keyword.has_key?(oauth, :require_introspection_client)
    end

    test "OAUTH_EXTRA_DCR_REDIRECTS is a comma-separated list" do
      System.delete_env("OAUTH_EXTRA_DCR_REDIRECTS")
      assert oauth_config(:dev)[:runtime_dcr_redirects] == []

      System.put_env("OAUTH_EXTRA_DCR_REDIRECTS", " https://a.example/cb, ,https://b.example/cb ")

      assert oauth_config(:dev)[:runtime_dcr_redirects] == [
               "https://a.example/cb",
               "https://b.example/cb"
             ]
    end

    test "OAUTH_DCR_ALLOW_ANY_HTTPS sets the open registration mode only when set" do
      System.delete_env("OAUTH_DCR_ALLOW_ANY_HTTPS")
      refute Keyword.has_key?(oauth_config(:dev), :dcr_allow_any_https)

      System.put_env("OAUTH_DCR_ALLOW_ANY_HTTPS", "true")
      assert oauth_config(:dev)[:dcr_allow_any_https] == true
    end
  end

  describe "mailer" do
    setup do
      Enum.each(
        ~w(MAILER_ADAPTER MAIL_FROM MAIL_FROM_NAME SMTP_HOST SMTP_PORT SMTP_USERNAME SMTP_PASSWORD SMTP_SSL SMTP_TLS MAILER_API_KEY MAILER_DOMAIN MAILER_BASE_URL),
        &System.delete_env/1
      )
    end

    test "unset in dev, the compile-time adapter stands" do
      refute Keyword.has_key?(mailer_config(:dev) || [], :adapter)
    end

    test "unset in prod, boot raises" do
      System.put_env("DATABASE_URL", "ecto://postgres:postgres@localhost/goodbase_prod")
      System.put_env("SECRET_KEY_BASE", String.duplicate("k", 64))

      assert_raise RuntimeError, ~r/MAILER_ADAPTER is missing/, fn -> mailer_config(:prod) end
    end

    test "disabled adapter boots in prod without mailer secrets and does not log full emails" do
      System.put_env("DATABASE_URL", "ecto://postgres:postgres@localhost/goodbase_prod")
      System.put_env("SECRET_KEY_BASE", String.duplicate("k", 64))
      System.put_env("MAILER_ADAPTER", "disabled")
      System.put_env("GA_API_KEY_SECRET", String.duplicate("g", 64))

      config = mailer_config(:prod)
      assert config[:adapter] == Swoosh.Adapters.Logger
      assert config[:log_full_email] == false
    end

    test "test ignores MAILER_ADAPTER so the suite keeps the Test adapter" do
      System.put_env("MAILER_ADAPTER", "smtp")
      refute Keyword.has_key?(mailer_config(:test) || [], :adapter)
    end

    test "MAIL_FROM and MAIL_FROM_NAME set the sender" do
      System.put_env("MAIL_FROM", "hello@acme.test")
      System.put_env("MAIL_FROM_NAME", "Acme")

      config = mailer_config(:dev)
      assert config[:from_address] == "hello@acme.test"
      assert config[:from_name] == "Acme"
    end

    test "smtp defaults to verified STARTTLS on 587 and authenticates with a username" do
      System.put_env("MAILER_ADAPTER", "smtp")
      System.put_env("SMTP_HOST", "smtp.acme.test")
      System.put_env("SMTP_USERNAME", "mailer")
      System.put_env("SMTP_PASSWORD", "pw")

      config = mailer_config(:dev)
      assert config[:adapter] == Swoosh.Adapters.SMTP
      assert config[:relay] == "smtp.acme.test"
      assert config[:port] == 587
      assert config[:ssl] == false
      assert config[:tls] == :always
      assert config[:auth] == :always
      assert config[:tls_options][:verify] == :verify_peer
      assert config[:tls_options][:server_name_indication] == ~c"smtp.acme.test"
    end

    test "SMTP_SSL=true moves to implicit TLS on 465, verified through sockopts" do
      System.put_env("MAILER_ADAPTER", "smtp")
      System.put_env("SMTP_HOST", "smtp.acme.test")
      System.put_env("SMTP_SSL", "true")

      config = mailer_config(:dev)
      assert config[:port] == 465
      assert config[:ssl] == true
      assert config[:sockopts][:verify] == :verify_peer
      assert config[:auth] == :never
      refute Keyword.has_key?(config, :username)
      refute Keyword.has_key?(config, :password)
    end

    test "SMTP_TLS=false and SMTP_PORT reach a local relay without TLS" do
      System.put_env("MAILER_ADAPTER", "smtp")
      System.put_env("SMTP_HOST", "localhost")
      System.put_env("SMTP_PORT", "1025")
      System.put_env("SMTP_TLS", "false")

      config = mailer_config(:dev)
      assert config[:port] == 1025
      assert config[:tls] == :never
    end

    test "smtp without SMTP_HOST, or with a bad SMTP_PORT, raises" do
      System.put_env("MAILER_ADAPTER", "smtp")
      assert_raise ArgumentError, ~r/SMTP_HOST is required/, fn -> mailer_config(:dev) end

      System.put_env("SMTP_HOST", "smtp.acme.test")
      System.put_env("SMTP_PORT", "70000")

      assert_raise ArgumentError, ~r/SMTP_PORT must be a port number/, fn ->
        mailer_config(:dev)
      end
    end

    test "mailgun takes the key, domain and base URL, and turns the API client on in dev" do
      System.put_env("MAILER_ADAPTER", "mailgun")
      System.put_env("MAILER_API_KEY", "mg-key")
      System.put_env("MAILER_DOMAIN", "mg.acme.test")
      System.put_env("MAILER_BASE_URL", "https://api.eu.mailgun.net/v3")

      {config, _imports} = read_runtime_config(:dev)
      mailer = get_in(config, [:goodbase, GoodBase.Mailer])

      assert mailer[:adapter] == Swoosh.Adapters.Mailgun
      assert mailer[:api_key] == "mg-key"
      assert mailer[:domain] == "mg.acme.test"
      assert mailer[:base_url] == "https://api.eu.mailgun.net/v3"
      assert get_in(config, [:swoosh, :api_client]) == Swoosh.ApiClient.Req
    end

    test "mailgun without MAILER_DOMAIN raises" do
      System.put_env("MAILER_ADAPTER", "mailgun")
      System.put_env("MAILER_API_KEY", "mg-key")

      assert_raise ArgumentError, ~r/MAILER_DOMAIN is required/, fn -> mailer_config(:dev) end
    end

    test "an API provider without MAILER_API_KEY raises" do
      System.put_env("MAILER_ADAPTER", "resend")
      assert_raise ArgumentError, ~r/MAILER_API_KEY is required/, fn -> mailer_config(:dev) end
    end

    test "an unknown adapter, or local in prod, raises" do
      System.put_env("MAILER_ADAPTER", "pigeon")
      assert_raise ArgumentError, ~r/MAILER_ADAPTER must be/, fn -> mailer_config(:dev) end

      System.put_env("MAILER_ADAPTER", "local")
      System.put_env("DATABASE_URL", "ecto://postgres:postgres@localhost/goodbase_prod")
      System.put_env("SECRET_KEY_BASE", String.duplicate("k", 64))
      assert_raise ArgumentError, ~r/local is for development/, fn -> mailer_config(:prod) end
    end
  end

  describe "DATABASE_URL" do
    setup do
      System.put_env("BRANCH_DB", "")
      :ok
    end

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

  describe "a BRANCH_DB saved in an env file" do
    setup %{runtime_config: runtime_config} do
      root =
        Path.join(System.tmp_dir!(), "goodbase_branch_db_#{System.unique_integer([:positive])}")

      File.mkdir_p!(Path.join(root, "config"))
      File.cp!(runtime_config, Path.join(root, "config/runtime.exs"))

      File.write!(
        Path.join(root, ".env.dev"),
        "DATABASE_URL=ecto://postgres:postgres@localhost/goodbase_dev\n"
      )

      File.write!(Path.join(root, ".env.dev.local"), "BRANCH_DB=my_change\n")
      File.write!(Path.join(root, ".env.test.local"), "BRANCH_DB=my_change\n")
      Process.put(:isolated_runtime_config, Path.join(root, "config/runtime.exs"))
      System.delete_env("BRANCH_DB")
      on_exit(fn -> File.rm_rf!(root) end)
    end

    test "stops dev when the shell sets DATABASE_URL, naming both databases but no password" do
      System.put_env("DATABASE_URL", "ecto://postgres:hunter2@db.local/scratch")

      error = assert_raise ArgumentError, fn -> repo_config(:dev) end

      assert error.message =~ ~s(the database "scratch" on db.local)
      assert error.message =~ "BRANCH_DB=my_change in "
      assert error.message =~ ".env.dev.local names goodbase_my_change_dev"
      assert error.message =~ "unset DATABASE_URL to use goodbase_my_change_dev"
      assert error.message =~ "BRANCH_DB= DATABASE_URL=..."
      refute error.message =~ "hunter2"
    end

    test "uses the saved database when DATABASE_URL comes from a file or is empty" do
      System.delete_env("DATABASE_URL")
      repo = repo_config(:dev)
      assert repo[:database] == "goodbase_my_change_dev"
      refute Keyword.has_key?(repo, :url)

      System.put_env("DATABASE_URL", "")
      System.delete_env("BRANCH_DB")
      assert repo_config(:dev)[:database] == "goodbase_my_change_dev"
    end

    test "an empty shell BRANCH_DB uses the shell's DATABASE_URL" do
      System.put_env("BRANCH_DB", "")
      System.put_env("DATABASE_URL", "ecto://postgres:postgres@localhost/scratch")
      assert repo_config(:dev)[:url] == "ecto://postgres:postgres@localhost/scratch"
    end

    test "tests keep the saved test database whatever the shell's DATABASE_URL" do
      System.put_env("DATABASE_URL", "ecto://postgres:postgres@localhost/scratch")
      partition = System.get_env("MIX_TEST_PARTITION")
      assert repo_config(:test)[:database] == "goodbase_my_change_test#{partition}"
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

  describe "Horde and DNS cluster" do
    setup do
      System.delete_env("DNS_CLUSTER_QUERY")
      System.delete_env("CLUSTER_TRUSTED_SUFFIXES")
    end

    test "CLUSTER_TRUSTED_SUFFIXES splits and trims in dev, leaves compile-time config when unset, and is ignored in test" do
      assert horde_config(:dev) == nil

      System.put_env("CLUSTER_TRUSTED_SUFFIXES", " .internal , , .fly.dev ")
      assert horde_config(:dev)[:trusted_suffixes] == [".internal", ".fly.dev"]
      assert horde_config(:test) == nil
    end

    test "DNS_CLUSTER_QUERY parses single, multi, and basename=query entries in prod" do
      System.put_env("DATABASE_URL", "ecto://postgres:postgres@localhost/goodbase_prod")
      System.put_env("SECRET_KEY_BASE", String.duplicate("k", 64))
      System.put_env("MAILER_ADAPTER", "postmark")
      System.put_env("MAILER_API_KEY", "pm-key")
      System.put_env("GA_API_KEY_SECRET", String.duplicate("g", 64))

      assert dns_cluster_query(:prod) == nil

      System.put_env("DNS_CLUSTER_QUERY", "myapp.internal")
      assert dns_cluster_query(:prod) == "myapp.internal"

      System.put_env(
        "DNS_CLUSTER_QUERY",
        "web=web.internal, , worker=worker.internal, other.internal"
      )

      assert dns_cluster_query(:prod) == [
               {"web", "web.internal"},
               {"worker", "worker.internal"},
               "other.internal"
             ]
    end

    test "malformed basename=query in DNS_CLUSTER_QUERY raises" do
      System.put_env("DATABASE_URL", "ecto://postgres:postgres@localhost/goodbase_prod")
      System.put_env("SECRET_KEY_BASE", String.duplicate("k", 64))
      System.put_env("MAILER_ADAPTER", "postmark")
      System.put_env("MAILER_API_KEY", "pm-key")
      System.put_env("GA_API_KEY_SECRET", String.duplicate("g", 64))

      for bad <- ["=app.internal", "web="] do
        System.put_env("DNS_CLUSTER_QUERY", bad)

        assert_raise ArgumentError, ~r/DNS_CLUSTER_QUERY/, fn ->
          dns_cluster_query(:prod)
        end
      end
    end
  end

  describe "rate limit flag" do
    setup do
      System.delete_env("RATE_LIMIT_ENABLED")
    end

    test "RATE_LIMIT_ENABLED=false turns rate limiting off" do
      System.put_env("RATE_LIMIT_ENABLED", "false")
      assert rate_limit_config()[:enabled] == false
    end

    test "RATE_LIMIT_ENABLED=true turns rate limiting on" do
      System.put_env("RATE_LIMIT_ENABLED", "true")
      assert rate_limit_config()[:enabled] == true
    end

    test "a RATE_LIMIT_ENABLED that is not true or false raises" do
      System.put_env("RATE_LIMIT_ENABLED", "maybe")

      assert_raise ArgumentError, ~r/RATE_LIMIT_ENABLED must be true or false/, fn ->
        rate_limit_config()
      end
    end

    test "unset, the flag is left to compile-time config" do
      assert rate_limit_config() == nil
    end
  end

  defp horde_config(env) do
    {config, _imports} = read_runtime_config(env)
    get_in(config, [:goodbase, GoodBase.Horde])
  end

  defp dns_cluster_query(env) do
    {config, _imports} = read_runtime_config(env)
    get_in(config, [:goodbase, :dns_cluster_query])
  end

  defp repo_config(env) do
    {config, _imports} = read_runtime_config(env)
    get_in(config, [:goodbase, GoodBase.Repo])
  end

  defp telemetry_config do
    {config, _imports} = read_runtime_config(:dev)
    get_in(config, [:goodbase_web, GoodBaseWeb.Telemetry])
  end

  defp rate_limit_config do
    {config, _imports} = read_runtime_config(:dev)
    get_in(config, [:goodbase, GoodBase.RateLimit])
  end

  defp debug_log_config do
    {config, _imports} = read_runtime_config(:dev)
    get_in(config, [:goodbase, GoodBase.DebugLog])
  end

  defp mcp_config do
    {config, _imports} = read_runtime_config(:dev)
    get_in(config, [:goodbase, GoodBase.MCP])
  end

  defp mailer_config(env) do
    {config, _imports} = read_runtime_config(env)
    get_in(config, [:goodbase, GoodBase.Mailer])
  end

  describe "auth settings" do
    test "AUTH_* env vars configure GoodBase.Auth booleans" do
      System.put_env("AUTH_MAGIC_LINK_ENABLED", "false")
      System.put_env("AUTH_PASSWORD_ENABLED", "true")
      System.put_env("AUTH_REGISTRATION_ENABLED", "false")
      System.put_env("AUTH_REQUIRE_EMAIL_CONFIRMATION", "false")

      cfg = auth_config()
      assert cfg[:magic_link_enabled] == false
      assert cfg[:password_enabled] == true
      assert cfg[:registration_enabled] == false
      assert cfg[:require_email_confirmation] == false
    end

    test "invalid AUTH_* boolean raises ArgumentError" do
      System.put_env("AUTH_MAGIC_LINK_ENABLED", "maybe")

      assert_raise ArgumentError, ~r/AUTH_MAGIC_LINK_ENABLED/, fn ->
        auth_config()
      end
    end
  end

  defp auth_config do
    {config, _imports} = read_runtime_config(:dev)
    get_in(config, [:goodbase, GoodBase.Auth])
  end

  defp oauth_config(env) do
    {config, _imports} = read_runtime_config(env)
    get_in(config, [:goodbase, GoodBase.Oauth])
  end

  defp read_runtime_config(env) do
    Config.Reader.read_imports!(Process.get(:isolated_runtime_config), env: env, target: :host)
  end
end
