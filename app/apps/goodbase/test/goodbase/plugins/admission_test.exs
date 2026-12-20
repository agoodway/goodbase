defmodule GoodBase.Plugins.AdmissionTest do
  use ExUnit.Case, async: false
  alias GoodBase.{Hooks, Plugins, TestEnv}
  alias GoodBase.HooksFixtures.{CommerceSource, FakeActivation, RecordingDelivery}
  alias GoodBase.Plugins.{Catalog, History, LifecyclePolicy, Registration, Runtime}

  @record %{
    id: "demo.plugin",
    activation: :installation,
    app: :demo_plugin,
    entry: __MODULE__,
    grants: []
  }

  def manifest do
    send(self(), :manifest)

    %{
      "id" => @record.id,
      "version" => "1.0.0",
      "format" => 1,
      "host_api" => "~> 1.0",
      "requires" => [],
      "services" => [],
      "schema" => nil,
      "handlers" => Process.get(:handlers, [])
    }
  end

  def handle(_, _, _, _), do: :ok

  def registrations do
    send(self(), :registrations)
    Process.get(:rows)
  end

  def hooks do
    send(self(), :hooks)
    if Process.delete(:rediscover), do: Plugins.candidate()
    CommerceSource.hooks()
  end

  def handlers, do: []
  def choices, do: []
  def workloads, do: [:demo_plugin]
  def definitions, do: %{jobs: [], flows: [], dynamic: []}
  def validate!(_), do: :ok
  def validate_catalog!(_), do: :ok
  def __routes__, do: Process.get(:routes, [%{path: "/one/list"}, %{path: "/two"}])
  def render(_), do: :ok

  setup do
    :ok = :application.load({:application, :demo_plugin, [vsn: ~c"1.0.0", modules: [__MODULE__]]})
    on_exit(fn -> Application.unload(:demo_plugin) end)
    configure()
  end

  defp configure(extra \\ []) do
    record = Map.put(@record, :allowed_kinds, Registration.kinds())

    TestEnv.put_env_on_exit(
      :goodbase,
      Plugins,
      Keyword.merge(
        [
          admitted: [record],
          registration_validators: Enum.map(Registration.kinds(), &{&1, __MODULE__})
        ],
        extra
      )
    )

    :ok
  end

  defp row(kind, options \\ %{module: __MODULE__}),
    do: %{kind: kind, key: "demo", capability: nil, options: options}

  defp build(rows, mode \\ :installation, extra \\ %{}) do
    Process.put(:rows, rows)

    Catalog.build!(
      [
        Map.merge(
          @record,
          Map.merge(%{activation: mode, allowed_kinds: Registration.kinds()}, extra)
        )
      ],
      %Hooks.Catalog{}
    )
  end

  test "same-package source precedes its handler in candidate and boot, once per build" do
    TestEnv.put_env_on_exit(:goodbase, Hooks,
      activation: {FakeActivation, self()},
      delivery: {RecordingDelivery, self()}
    )

    Process.put(:handlers, [
      %{"id" => "observe", "key" => "commerce.order.completed", "kind" => "live", "contract" => 1}
    ])

    Process.put(:rows, Enum.map([:hook_source, :hook_provider, :rule_provider], &row/1))

    for catalog <- [fn -> Plugins.candidate() end, fn -> Hooks.build_runtime!().plugins end] do
      assert {:ok, _} = Catalog.fetch_handler(catalog.(), @record.id, "observe")

      for event <- [:manifest, :registrations, :hooks] do
        assert_received ^event
        refute_received ^event
      end
    end

    {opts, _, _} = Plugins.prepare!(sources: [])
    assert opts[:providers] == [__MODULE__]
    assert opts[:rule_providers] == [__MODULE__]
  end

  test "source discovery rejects recursion and clears the guard after failure" do
    Process.put(:rows, [row(:hook_source)])
    Process.put(:rediscover, true)
    assert_raise ArgumentError, ~r/recursive/, fn -> Plugins.candidate() end
    assert %Catalog{} = Plugins.candidate()
  end

  test "infrastructure requires exact options and cannot grant capabilities" do
    modules =
      ~w(notification_source settings_source email_template_source feature_flag_source storage_uploader hook_source hook_provider rule_provider browser_plug account_on_mount workload_source)a

    rows =
      Enum.map(modules, &row/1) ++
        [
          row(:pgflow_group, %{module: __MODULE__, workload: :demo_plugin}),
          row(:command_palette_provider, %{hook: "search.palette"}),
          row(:admin_navigation, %{path: "/admin", item: :demo, label: "Demo"}),
          row(:user_menu, %{path: "/demo", label: "Demo", hide_while_impersonating: true}),
          row(:root_body, %{module: __MODULE__, function: :render}),
          row(:pre_parser_plug, %{module: __MODULE__, prefixes: ["/whip", "/whep"]}),
          row(:admin_router, %{module: __MODULE__, prefixes: ["/one", "/two"]}),
          row(:socket, %{module: __MODULE__, profile: :member, path: "/socket"})
        ]

    for r <- rows do
      assert [_] = Registration.list(build([r]), r.kind)
      assert_raise ArgumentError, fn -> build([put_in(r.options[:unknown], true)]) end
      assert_raise ArgumentError, fn -> build([Map.put(r, :owns, true)]) end

      if Map.has_key?(r.options, :module) do
        assert_raise ArgumentError, fn -> build([put_in(r.options.module, String)]) end
      end
    end
  end

  test "source checks happen before callbacks" do
    source = row(:hook_source)

    for rows <- [
          [source, source],
          [put_in(source.options.module, String)],
          [put_in(source.options[:unknown], 1)]
        ] do
      Process.put(:rows, rows)
      assert_raise ArgumentError, fn -> Plugins.prepare!(sources: []) end
    end

    Process.put(:rows, [source])
    assert_raise ArgumentError, fn -> Plugins.prepare!(sources: [__MODULE__]) end
    configure(registration_validators: [hook_source: false])
    assert_raise ArgumentError, fn -> Plugins.prepare!(sources: []) end
    refute_received :hooks
  end

  test "required installation infrastructure may omit a workload selector" do
    runtime = row(:runtime, %{supervisor: __MODULE__, scope: :node, startup: :required})
    catalog = build([runtime])
    policy = Map.fetch!(catalog.lifecycle, {@record.id, "demo"})
    assert %{startup: :required, workload: nil} = policy
    assert Runtime.selected?(catalog, policy)
    assert_raise ArgumentError, fn -> build([runtime], :account) end
    assert_raise ArgumentError, fn -> build([put_in(runtime.options.scope, :cluster)]) end
  end

  test "runtime grants and sequential owner deadlines" do
    runtime = row(:runtime, %{supervisor: __MODULE__, scope: :node})
    [r] = Registration.list(build([runtime]), :runtime)

    assert %{startup: :async, shutdown_ms: 5000, owner_shutdown_ms: 6500, workload: nil} =
             LifecyclePolicy.resolve!(r, %{})

    opts =
      Map.merge(runtime.options, %{
        workload: {:demo_plugin, :media},
        startup: :required,
        shutdown_ms: 305_000
      })

    large = %{runtime | options: opts}
    assert_raise ArgumentError, fn -> build([large]) end
    limits = %{lifecycle_limits: %{"demo" => 305_000}}
    catalog = build([large], :installation, limits)
    assert Plugins.with_candidate(catalog, &LifecyclePolicy.max_shutdown_ms/0) == 306_500

    both = build([large, %{runtime | key: "second"}], :installation, limits)
    assert Plugins.with_candidate(both, &LifecyclePolicy.max_shutdown_ms/0) == 313_000

    for bad <- [
          %{scope: :cluster},
          %{workload: nil},
          %{shutdown_ms: 305_001},
          %{shutdown_ms: 0},
          %{shutdown_ms: :infinity}
        ] do
      assert_raise ArgumentError, fn ->
        build([%{large | options: Map.merge(opts, bad)}], :installation, limits)
      end
    end

    assert_raise ArgumentError, fn -> build([large], :account, limits) end
  end

  test "policies require exact installation grants and keep actions private" do
    api =
      %{
        row(:api_router, %{module: __MODULE__, prefix: "/one", policy: :search})
        | capability: "read"
      }
      |> Map.put(:owns, true)

    Process.put(:routes, [%{path: "/one/list"}])

    for grant <- [%{}, %{{:api_router, "other", :search} => %{list: :read}}] do
      assert_raise ArgumentError, fn ->
        build([api], :installation, %{registration_policies: grant})
      end
    end

    policies = %{
      registration_policies: %{
        {:api_router, "demo", :search} => %{list: :private_action}
      }
    }

    assert_raise ArgumentError, fn -> build([api], :account, policies) end
    [r] = Registration.list(build([api], :installation, policies), :api_router)
    assert Registration.policy!(r, :list) == :private_action
    assert_raise ArgumentError, fn -> Registration.policy!(r, :delete) end
    refute Jason.encode!(Registration.public(r)) =~ "private_action"
  end

  test "legacy top-level host config keys are rejected" do
    TestEnv.merge_keyword_env(:goodbase, Plugins, registration_policies: %{})

    assert_raise ArgumentError,
                 ~r/legacy GoodBase\.Plugins :registration_policies/,
                 &Plugins.candidate/0

    configure(lifecycle_limits: %{})

    assert_raise ArgumentError,
                 ~r/legacy GoodBase\.Plugins :lifecycle_limits/,
                 &Plugins.candidate/0

    configure()
    TestEnv.put_env_on_exit(:goodbase, Runtime, placements: %{})

    assert_raise ArgumentError,
                 ~r/legacy GoodBase\.Plugins\.Runtime :placements/,
                 &Plugins.candidate/0
  end

  test "prefix unions are closed, segment bounded and collision checked" do
    router = row(:public_router, %{module: __MODULE__, prefixes: ["/one", "/two"]})
    assert build([router])
    assert_raise ArgumentError, fn -> build([router], :managed) end

    for prefixes <- [[], ["/one"], ["/one", "/two", "/two"], ["/one", "/two", "/two/nested"]] do
      assert_raise ArgumentError, fn -> build([put_in(router.options.prefixes, prefixes)]) end
    end

    assert_raise ArgumentError, fn -> build([put_in(router.options[:prefix], "/one")]) end

    assert_raise ArgumentError, fn ->
      build([router, row(:socket, %{module: __MODULE__, path: "/two/ws", profile: :member})])
    end

    Process.put(:routes, [%{path: "/ones"}])
    assert_raise ArgumentError, fn -> build([router]) end
  end

  test "private callback names and selections stay outside the public contract" do
    head = row(:root_head, %{module: __MODULE__, function: :render})
    c = build([head])
    fingerprint = History.check!(c, [], %{}).fingerprint

    assert History.check!(%{c | selected_workloads: MapSet.new([:other])}, [], %{}).fingerprint ==
             fingerprint

    refute History.check!(build([Map.put(head, :revision, 2)]), [], %{}).fingerprint ==
             fingerprint

    assert [%{"registrations" => [%{"options" => opts}]}] = Catalog.public(c)
    assert opts == %{}
    assert_raise ArgumentError, fn -> build([put_in(head.options.function, :missing)]) end
  end
end
