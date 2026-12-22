defmodule GoodBase.Webhooks.Inbound.CatalogTest do
  use ExUnit.Case, async: false

  alias GoodBase.Webhooks.Inbound.{Catalog, Example}

  defmodule HmacHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "hmac_test",
      name: "HMAC Test",
      verifier: {:hmac_sha256, header: "X-Sig", prefix: "sha256=", encoding: :hex}

    @impl true
    def handle_event(_event), do: :ok
  end

  defmodule BearerHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "bearer_test",
      name: "Bearer Test",
      verifier: :bearer

    @impl true
    def handle_event(_event), do: :ok
  end

  defmodule HeaderSecretHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "header_test",
      name: "Header Secret Test",
      verifier: {:header_secret, header: "X-Webhook-Token"}

    @impl true
    def handle_event(_event), do: :ok
  end

  defmodule ConfigurableHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "configurable_test",
      name: "Configurable Test",
      verifier: :configurable

    @impl true
    def handle_event(_event), do: :ok
  end

  defmodule CustomHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "custom_test",
      name: "Custom Test",
      verifier: :custom

    @impl true
    def verify(_conn, _raw_body, _secrets), do: :ok

    @impl true
    def handle_event(_event), do: :ok
  end

  defmodule CustomMissingVerifyHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "custom_broken",
      name: "Broken Custom",
      verifier: :custom

    @impl true
    def handle_event(_event), do: :ok
  end

  defmodule BadKeyHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "Bad-Key",
      name: "Bad Key"

    @impl true
    def handle_event(_event), do: :ok
  end

  defmodule DupKeyHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "example",
      name: "Duplicate Example"

    @impl true
    def handle_event(_event), do: :ok
  end

  defmodule BadVerifierHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "bad_verifier",
      name: "Bad Verifier",
      verifier: {:hmac_sha256, prefix: "sha256="}

    @impl true
    def handle_event(_event), do: :ok
  end

  defmodule UnannotatedHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "unannotated_scope",
      name: "Unannotated Scope"

    @impl true
    def handle_event(_event), do: :ok
  end

  defmodule InstallationOnlyHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "install_only",
      name: "Install Only",
      scope: :installation

    @impl true
    def handle_event(_event), do: :ok
  end

  defmodule AccountOnlyHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "account_only",
      name: "Account Only",
      scope: :account

    @impl true
    def handle_event(_event), do: :ok
  end

  defmodule BothScopeHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "both_scope",
      name: "Both Scope",
      scope: :both

    @impl true
    def handle_event(_event), do: :ok
  end

  defmodule BadScopeHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "bad_scope",
      name: "Bad Scope",
      scope: :organization

    @impl true
    def handle_event(_event), do: :ok
  end

  defmodule BehaviourOnlyHandler do
    @behaviour GoodBase.Webhooks.Inbound.Handler

    @impl true
    def key, do: "behaviour_only"
    @impl true
    def name, do: "Behaviour Only"
    @impl true
    def description, do: ""
    @impl true
    def verifier, do: :bearer
    @impl true
    def handle_event(_event), do: :ok
  end

  setup do
    previous = Application.get_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound)
    previous_extra = Application.get_env(:goodbase_webhooks, :extra_inbound_handlers)

    on_exit(fn ->
      case previous do
        nil -> Application.delete_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound)
        val -> Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound, val)
      end

      case previous_extra do
        nil -> Application.delete_env(:goodbase_webhooks, :extra_inbound_handlers)
        val -> Application.put_env(:goodbase_webhooks, :extra_inbound_handlers, val)
      end
    end)

    :ok
  end

  defp put_handlers(handlers) do
    Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound, handlers: handlers)
  end

  defp put_extra_handlers(extra) do
    Application.put_env(:goodbase_webhooks, :extra_inbound_handlers, extra)
  end

  test "the example handler is configured in test and provides sensible defaults" do
    assert Catalog.fetch("example") == {:ok, Example}
    assert Catalog.known?("example")
    refute Catalog.known?("nope")
    assert Example.verifier() == :standard_webhooks
    assert Example.extract_metadata(%Plug.Conn{}, %{}) == %{}
    assert Example.handle_challenge(%Plug.Conn{}, "", %{}) == :continue
    assert Example.handle_event(%{event_type: "example:ping"}) == :ok
    assert Example.handle_event(%{event_type: "example:other"}) == :ignore
  end

  test "validate!/0 passes for all valid verifier shapes" do
    put_handlers([
      Example,
      HmacHandler,
      BearerHandler,
      HeaderSecretHandler,
      ConfigurableHandler,
      CustomHandler
    ])

    assert Catalog.validate!() == :ok
  end

  test "validate!/0 raises on invalid handlers, malformed keys, duplicates, bad scopes, and bad verifiers" do
    for {handlers, pattern} <- [
          {[String], ~r/not a GoodBase\.Webhooks\.Inbound\.Handler/},
          {[BadKeyHandler], ~r/key/},
          {[Example, DupKeyHandler], ~r/duplicate/},
          {[BadScopeHandler], ~r/scope/},
          {[BadVerifierHandler], ~r/verifier/},
          {[CustomMissingVerifyHandler], ~r/verify\/3/}
        ] do
      put_handlers(handlers)
      assert_raise ArgumentError, pattern, fn -> Catalog.validate!() end
    end
  end

  test "filters handlers by scope and defaults omitted scope to :installation" do
    put_handlers([
      UnannotatedHandler,
      BehaviourOnlyHandler,
      InstallationOnlyHandler,
      AccountOnlyHandler,
      BothScopeHandler
    ])

    assert Catalog.validate!() == :ok

    assert Catalog.handlers(:installation) == [
             UnannotatedHandler,
             BehaviourOnlyHandler,
             InstallationOnlyHandler,
             BothScopeHandler
           ]

    assert Catalog.handlers(:account) == [AccountOnlyHandler, BothScopeHandler]

    assert Catalog.fetch_for_scope("unannotated_scope", :installation) ==
             {:ok, UnannotatedHandler}

    assert Catalog.fetch_for_scope("unannotated_scope", :account) == {:error, :ineligible}
    assert Catalog.fetch_for_scope("behaviour_only", :account) == {:error, :ineligible}
    assert Catalog.fetch_for_scope("install_only", :account) == {:error, :ineligible}
    assert Catalog.fetch_for_scope("account_only", :account) == {:ok, AccountOnlyHandler}
    assert Catalog.fetch_for_scope("account_only", :installation) == {:error, :ineligible}
    assert Catalog.fetch_for_scope("both_scope", :installation) == {:ok, BothScopeHandler}
    assert Catalog.fetch_for_scope("both_scope", :account) == {:ok, BothScopeHandler}
    assert Catalog.fetch_for_scope("missing", :account) == {:error, :unknown}
  end

  test "inbound permissions grant Owner and Admin defaults, not Member" do
    alias GoodBase.Authorization.Catalog, as: AuthCatalog

    assert "inbound_webhooks:view" in AuthCatalog.template(:admin)
    assert "inbound_webhooks:manage" in AuthCatalog.template(:admin)
    refute "inbound_webhooks:view" in AuthCatalog.template(:member)
    refute "inbound_webhooks:manage" in AuthCatalog.template(:member)
  end

  test "merges :extra_inbound_handlers before configured handlers as host owners" do
    put_extra_handlers(
      payments: CustomHandler,
      suite: [BearerHandler, AccountOnlyHandler],
      disabled: false,
      omitted: nil
    )

    put_handlers([Example])

    assert Catalog.validate!() == :ok
    assert Catalog.handlers() == [CustomHandler, BearerHandler, AccountOnlyHandler, Example]
    assert Catalog.fetch_for_scope("custom_test", :installation) == {:ok, CustomHandler}
    assert Catalog.fetch_for_scope("account_only", :account) == {:ok, AccountOnlyHandler}
    assert Catalog.fetch_for_scope("account_only", :installation) == {:error, :ineligible}

    assert {:ok, %{owner: :host, module: CustomHandler}} = Catalog.descriptor("custom_test")
  end

  test "validate!/0 rejects malformed, duplicate, or invalid :extra_inbound_handlers" do
    put_handlers([Example])

    put_extra_handlers([CustomHandler])
    assert_raise ArgumentError, ~r/keyword list/, fn -> Catalog.validate!() end

    put_extra_handlers(payments: Example)
    assert_raise ArgumentError, ~r/duplicate/, fn -> Catalog.validate!() end

    put_extra_handlers(payments: DupKeyHandler)
    assert_raise ArgumentError, ~r/duplicate/, fn -> Catalog.validate!() end

    put_extra_handlers(payments: CustomMissingVerifyHandler)
    assert_raise ArgumentError, ~r/verify\/3/, fn -> Catalog.validate!() end
  end
end
