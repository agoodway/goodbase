defmodule GoodBase.Webhooks.Inbound.PluginAdmissionTest do
  use ExUnit.Case, async: false
  alias GoodBase.{Plugins, TestEnv}
  alias GoodBase.Webhooks.Inbound
  alias GoodBase.Webhooks.Inbound.{Catalog, Handler}

  defmodule Both do
    use Handler,
      key: "fixture_events",
      name: "Events",
      scope: :both,
      verifier: {:hmac_sha256, header: "X-Signature", encoding: :hex}

    @impl true
    def handle_event(_), do: :ok
  end

  defmodule Dynamic do
    use Handler, key: "before", name: "Dynamic", scope: :account, verifier: :bearer
    defoverridable key: 0, scope: 0, verifier: 0

    @impl true
    def key, do: if(Process.get(:changed), do: "after", else: super())
    @impl true
    def scope, do: if(Process.get(:changed), do: :installation, else: super())
    @impl true
    def verifier, do: Process.get(:verifier, super())
    @impl true
    def sensitive_headers, do: if(Process.get(:changed), do: [], else: ["X-Private"])
    @impl true
    def handle_event(_), do: :ok
  end

  defmodule Global do
    use Handler, key: "fixture_global", name: "Global"
    @impl true
    def handle_event(_), do: :ok
  end

  defmodule MissingVerifier do
    use Handler, key: "fixture_custom", name: "Custom", verifier: :custom
    @impl true
    def handle_event(_), do: :ok
  end

  defmodule Incomplete do
    defdelegate key(), to: Global
    defdelegate name(), to: Global
    defdelegate description(), to: Global
    defdelegate verifier(), to: Global
    defdelegate handle_event(event), to: Global
  end

  def manifest do
    %{
      "format" => 1,
      "id" => "fixture.events",
      "version" => "1.0.0",
      "host_api" => "~> 1.0",
      "requires" => [],
      "handlers" => [],
      "services" => [],
      "schema" => nil
    }
  end

  def handle(_, _, _, _), do: :ok
  def services, do: []
  def call(_, _, _, _), do: :ok
  def extensions, do: %{inbound_webhooks: Process.get(:receivers)}

  setup do
    :ok =
      :application.load(
        {:application, :receiver_fixture, [vsn: ~c"1.0.0", modules: [__MODULE__]]}
      )

    on_exit(fn -> Application.unload(:receiver_fixture) end)
    TestEnv.put_env_on_exit(:goodbase, Plugins, [])
    TestEnv.put_env_on_exit(:goodbase_webhooks, Inbound, handlers: [])
    :ok
  end

  defp prepare(mode, handlers) do
    Process.put(
      :receivers,
      Enum.with_index(handlers, fn handler, i ->
        %{id: "receive_#{i}", handler: handler, version: 1}
      end)
    )

    admission = %{
      id: "fixture.events",
      app: :receiver_fixture,
      entry: __MODULE__,
      adapter: __MODULE__,
      grants: [],
      activation: mode
    }

    Application.put_env(:goodbase, Plugins, admitted: [admission])
    {_, candidate, _} = Plugins.prepare!(sources: [])
    candidate
  end

  test "dual scope contributions pass preflight for all authorities and expose only normalized data" do
    for mode <- [:account, :managed, :installation] do
      candidate = prepare(mode, [Both])

      assert [%{activation: ^mode, module: Both, owner: {:plugin, "fixture.events", "receive_0"}}] =
               Catalog.descriptors(candidate)

      assert [
               %{
                 "extensions" => %{
                   "inbound_webhooks" => [
                     %{
                       "key" => "fixture_events",
                       "scope" => "both",
                       "verifier" => "hmac_sha256",
                       "options" => %{"encoding" => "hex"}
                     }
                   ]
                 }
               }
             ] = Plugins.Catalog.public(candidate)

      assert candidate.activation["fixture.events"].capabilities == ["receive_0"]
    end
  end

  test "receiver lookup uses the exact verification policy admitted at boot" do
    candidate = prepare(:installation, [Dynamic])
    Process.put(:changed, true)
    Process.put(:verifier, :standard_webhooks)

    assert [%{key: "before", scope: :account} = descriptor] = Catalog.descriptors(candidate)
    assert {:ok, {:bearer, %{}}} = Catalog.verifier(descriptor)
    assert ["x-private"] == Catalog.sensitive_headers(descriptor)
  end

  test "plugin verifier options cannot be ignored or override each other" do
    for opts <- [
          [header: "x", typo: 1],
          [header: "x", header: "y"],
          [header: "x", timestamp_tolerance_seconds: 30]
        ] do
      Process.put(:verifier, {:hmac_sha256, opts})
      assert_raise ArgumentError, fn -> prepare(:installation, [Dynamic]) end
    end
  end

  test "installation receivers reject non-global activations and incomplete handlers" do
    assert prepare(:installation, [Global]).order == ["fixture.events"]

    for mode <- [:account, :managed] do
      assert_raise ArgumentError, ~r/fixture_global/, fn -> prepare(mode, [Global]) end
    end

    for handler <- [MissingVerifier, Incomplete, String] do
      assert_raise ArgumentError, fn -> prepare(:installation, [handler]) end
    end
  end

  test "candidate checks include every owner even for the same handler module" do
    before = Plugins.catalog()

    assert_raise ArgumentError, ~r/fixture_events.*receive_0.*receive_1/, fn ->
      prepare(:installation, [Both, Both])
    end

    Application.put_env(:goodbase_webhooks, Inbound, handlers: [Both])

    assert_raise ArgumentError, ~r/fixture_events.*host.*fixture.events/, fn ->
      prepare(:managed, [Both])
    end

    assert Plugins.catalog() == before
  end
end
