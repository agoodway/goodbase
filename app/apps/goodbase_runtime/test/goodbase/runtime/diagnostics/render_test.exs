defmodule GoodBase.Runtime.Diagnostics.RenderTest do
  use ExUnit.Case, async: false

  alias GoodBase.Runtime.Diagnostics.Render
  alias GoodBase.Runtime.Observation.Event
  alias Phoenix.LiveView.{Component, Diff, Rendered, Socket}

  defmodule Probe do
    use Phoenix.LiveComponent

    @impl true
    def update(%{fail: true}, _socket), do: raise("secret-canary")
    def update(assigns, socket), do: {:ok, assign(socket, assigns)}

    @impl true
    def render(%{fail_render: true}), do: raise("secret-canary")

    def render(_) do
      %Rendered{static: ["<div></div>"], dynamic: fn _ -> [] end, fingerprint: 42, root: true}
    end
  end

  @view "GoodBaseWeb.AccountSettingsLive"
  @component "GoodBase.Runtime.Diagnostics.RenderTest.Probe"
  @labels for kind <- ["lv.render", "lv.component_update"],
              {key, label} <- [{"view", @view}, {"component", @component}],
              into: %{},
              do: {{kind, key}, MapSet.new([label])}

  setup do
    {:ok, _} = Application.ensure_all_started(:telemetry)

    socket = %Socket{
      view: GoodBaseWeb.AccountSettingsLive,
      transport_pid: self(),
      id: "secret-canary"
    }

    %{socket: socket, callbacks: Render.callbacks(@labels)}
  end

  def handle(name, measurements, metadata, {pid, callbacks}) when pid == self() do
    spec = Map.fetch!(callbacks, name)
    result = spec.project.(measurements, metadata)
    send(pid, {spec.kind, spec.phase, metadata.telemetry_span_context, result})
  end

  def handle(_, _, _, _), do: :ok

  defp attach(callbacks) do
    id = make_ref()

    :ok =
      :telemetry.attach_many(id, Map.keys(callbacks), &__MODULE__.handle/4, {self(), callbacks})

    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp components(socket) do
    component = %Component{component: Probe, id: "secret-canary", assigns: %{id: "secret-canary"}}
    root = %Rendered{static: ["", ""], dynamic: fn _ -> [component] end, fingerprint: 1}
    {_, _, components} = Diff.render(socket, root, Diff.new_fingerprints(), Diff.new_components())
    components
  end

  defp assert_span(kind, phase, attrs) do
    assert_received {^kind, "start", ref, {:ok, ^attrs, nil, []}}
    assert is_reference(ref)
    assert_received {^kind, ^phase, ^ref, {:ok, ^attrs, duration, []}}
    assert is_integer(duration) and duration >= 0

    save =
      Path.expand("../../../fixtures/events/save.json", __DIR__)
      |> File.read!()
      |> Jason.decode!()

    endpoint = List.last(save["events"])

    payload = %{
      endpoint
      | "kind" => kind,
        "phase" => phase,
        "attrs" => attrs,
        "duration_us" => duration
    }

    assert {:ok, _} = Event.stage(save["epoch"], Map.delete(payload, "seq"), @labels)
  end

  test "LiveView diff emits separate batch update, single update and component render spans",
       ctx do
    assert map_size(ctx.callbacks) == 6
    attach(ctx.callbacks)
    components = components(ctx.socket)
    attrs = %{"view" => @view, "component" => @component, "connected" => true}
    assert_span("lv.component_update", "stop", attrs)

    update = {{Probe, "secret-canary"}, %{value: "secret-canary"}}
    assert {_, _} = Diff.update_component(ctx.socket, components, update)
    assert_span("lv.component_update", "stop", attrs)
    assert_span("lv.render", "stop", Map.merge(attrs, %{"force" => false, "changed" => true}))
    refute_received {_, _, _, _}
  end

  test "real update and render exceptions propagate while projected fields stay closed", ctx do
    components = components(ctx.socket)
    attach(ctx.callbacks)
    attrs = %{"view" => @view, "component" => @component, "connected" => true}

    for key <- [:fail, :fail_render] do
      assert_raise RuntimeError, "secret-canary", fn ->
        Diff.update_component(ctx.socket, components, {{Probe, "secret-canary"}, %{key => true}})
      end
    end

    assert_span("lv.component_update", "exception", attrs)
    assert_span("lv.component_update", "stop", attrs)

    assert_span(
      "lv.render",
      "exception",
      Map.merge(attrs, %{"force" => false, "changed" => true})
    )
  end

  test "view render preserves false, omitted measurements and measured zero", ctx do
    meta = %{
      socket: %{ctx.socket | transport_pid: nil},
      force?: true,
      changed?: false,
      id: "secret-canary"
    }

    attrs = %{"view" => @view, "connected" => false, "force" => true, "changed" => false}
    start = ctx.callbacks[[:phoenix, :live_view, :render, :start]]
    stop = ctx.callbacks[[:phoenix, :live_view, :render, :stop]]
    assert {:ok, ^attrs, nil, []} = start.project.(%{duration: 123}, meta)
    assert {:ok, ^attrs, 0, []} = stop.project.(%{duration: 0}, meta)
    native = System.convert_time_unit(1234, :microsecond, :native)
    assert {:ok, ^attrs, 1234, []} = stop.project.(%{duration: native}, meta)

    for measurements <- [%{}, %{duration: -1}, %{duration: "secret-canary"}] do
      assert {:ok, ^attrs, nil, ["timing_missing"]} = stop.project.(measurements, meta)
    end
  end

  test "unknown modules are redacted and malformed fields never become attributes", ctx do
    render = ctx.callbacks[[:phoenix, :live_view, :render, :start]].project
    update = ctx.callbacks[[:phoenix, :live_component, :update, :start]].project
    socket = %{ctx.socket | view: SecretCanary}
    attrs = %{"connected" => true, "view" => "other", "component" => "other"}

    assert {:ok, ^attrs, nil, ["redacted"]} =
             render.(%{}, %{socket: socket, component: SecretCanary})

    for meta <- [
          %{},
          %{socket: %{}},
          %{socket: socket, component: "secret-canary"},
          %{socket: socket, changed?: "secret-canary"},
          %{socket: %{socket | view: nil}}
        ] do
      assert {:error, :projection} = render.(%{}, meta)
    end

    assert {:error, :projection} = update.(%{}, %{socket: socket})
  end
end
