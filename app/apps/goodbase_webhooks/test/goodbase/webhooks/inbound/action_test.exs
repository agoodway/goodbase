defmodule GoodBase.Webhooks.Inbound.ActionTest do
  use GoodBase.DataCase, async: false

  import Ecto.Query
  import GoodBase.InboundWebhooksFixtures

  alias GoodBase.Repo
  alias GoodBase.Webhooks.Inbound.{Action, Attempt, Catalog, Event, ProcessJob}

  # With timeout: 0, Jido runs the action inline, so `self()` is the test process.
  defmodule CreateContact do
    use Jido.Action,
      name: "create_contact",
      description: "Create a contact",
      schema: [
        email: [type: :string, required: true],
        name: [type: :string, required: true],
        tier: [type: :string, default: "free"]
      ]

    use GoodBase.Webhooks.Inbound.Action, key: "contact_direct"

    @impl Jido.Action
    def run(params, context) do
      send(self(), {:ran, params, context})
      {:ok, %{}}
    end
  end

  defmodule WrappedContact do
    use Jido.Action,
      name: "wrapped_contact",
      description: "Create a contact from a provider envelope",
      schema: [
        email: [type: :string, required: true],
        name: [type: :string, required: true],
        tier: [type: :string, default: "free"]
      ]

    use GoodBase.Webhooks.Inbound.Action, key: "contact_wrapped"

    @impl GoodBase.Webhooks.Inbound.Action
    def transform(%{event_type: "contact.created", payload: %{"properties" => p}})
        when is_map(p),
        do: {:ok, %{email: p["email"], name: p["fullName"]}}

    def transform(%{event_type: "contact.widened"}),
      do: {:ok, %{email: "a@b.c", name: "A", role: "admin"}}

    def transform(%{event_type: "contact.created"}), do: {:error, :invalid_contact}
    def transform(_event), do: :ignore

    @impl Jido.Action
    def run(params, context) do
      send(self(), {:ran, params, context})
      {:ok, %{}}
    end
  end

  defmodule Flaky do
    use Jido.Action,
      name: "flaky",
      description: "Fails, crashes or returns directives",
      schema: []

    use GoodBase.Webhooks.Inbound.Action, key: "flaky_action"

    @impl Jido.Action
    def run(params, context) do
      send(self(), {:ran, params, context})

      case context.webhook.event_type do
        "fail" -> {:error, "downstream unavailable"}
        "crash" -> raise "boom"
        "directive" -> {:ok, %{}, [:some_directive]}
      end
    end
  end

  setup do
    prev = Application.get_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound)

    Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound,
      handlers: [CreateContact, WrappedContact, Flaky]
    )

    on_exit(fn ->
      case prev do
        nil -> Application.delete_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound)
        val -> Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound, val)
      end
    end)

    :ok
  end

  defp stored_event(handler, attrs) do
    ep = inbound_endpoint_fixture(handler: handler)
    ep |> inbound_event_fixture(attrs) |> Event.with_decoded_payload()
  end

  defp handle(handler, attrs) do
    Action.handle_event(Catalog.fetch!(handler), stored_event(handler, attrs), &Jido.Exec.run/4)
  end

  defp runs_count do
    Repo.aggregate(
      from(r in "runs", prefix: "pgflow", where: r.flow_slug == "webhook_inbound_process"),
      :count
    )
  end

  test "action handlers pass catalog validation" do
    assert Catalog.validate!() == :ok
  end

  test "direct JSON and a provider envelope reach run/2 with the same validated params" do
    ev =
      stored_event("contact_direct",
        event_type: "contact.created",
        external_id: "evt_1",
        raw_body: ~s|{"email":"ada@example.org","name":"Ada","account_id":"x","scope":"y"}|
      )

    me = self()

    run = fn mod, params, context, opts ->
      send(me, {:opts, opts})
      Jido.Exec.run(mod, params, context, opts)
    end

    assert Action.handle_event(CreateContact, ev, run) == :ok
    assert_receive {:opts, opts}
    assert opts[:max_retries] == 0
    assert_receive {:ran, direct_params, context}
    assert direct_params == %{email: "ada@example.org", name: "Ada", tier: "free"}
    assert context.scope == nil

    assert context.webhook == %{
             event_id: ev.id,
             endpoint_id: ev.endpoint_id,
             external_id: "evt_1",
             event_type: "contact.created",
             received_at: ev.received_at
           }

    assert handle("contact_wrapped",
             event_type: "contact.created",
             raw_body: ~s|{"properties":{"email":"ada@example.org","fullName":"Ada"}}|
           ) == :ok

    assert_receive {:ran, ^direct_params, _}
  end

  test "an explicit null is validated rather than defaulted, without echoing values" do
    assert {:error, :permanent, message} =
             handle("contact_direct", raw_body: ~s|{"email":"a@b.c","name":"A","tier":null}|)

    refute message =~ "a@b.c"
    refute_received {:ran, _, _}
  end

  test "ignored, rejected, widened and malformed inputs never run the action" do
    assert handle("contact_wrapped", event_type: "other", raw_body: "{}") == :ignore

    assert {:error, :permanent, _} =
             handle("contact_wrapped", event_type: "contact.created", raw_body: "{}")

    assert {:error, :permanent, widened} =
             handle("contact_wrapped", event_type: "contact.widened", raw_body: "{}")

    assert widened =~ "undeclared"

    assert handle("contact_direct", raw_body: "[1,2]") ==
             {:error, :permanent, "payload is not a JSON object"}

    assert {:error, :permanent, _} = handle("contact_direct", raw_body: ~s|{"email":"a@b.c"}|)
    refute_received {:ran, _, _}
  end

  test "zero-input actions receive an empty map" do
    assert {:error, "downstream unavailable"} =
             handle("flaky_action", event_type: "fail", raw_body: ~s|{"x":1}|)

    assert_received {:ran, params, _}
    assert params == %{}
  end

  test "account events fail permanently without running the action" do
    ev = %{
      stored_event("contact_direct", raw_body: ~s|{"email":"a@b.c","name":"A"}|)
      | account_id: Ecto.UUID.generate()
    }

    assert {:error, :permanent, _} =
             Action.handle_event(CreateContact, ev, fn _, _, _, _ -> flunk("ran") end)
  end

  test "ProcessJob retries execution failures once per attempt and rejects directives" do
    ep = inbound_endpoint_fixture(handler: "flaky_action")
    fail = inbound_event_fixture(ep, event_type: "fail", raw_body: "{}")
    crash = inbound_event_fixture(ep, event_type: "crash", raw_body: "{}")
    directive = inbound_event_fixture(ep, event_type: "directive", raw_body: "{}")
    before = runs_count()

    assert ProcessJob.run(%{"ids" => [fail.id, crash.id, directive.id]}) ==
             %{"retrying" => 2, "failed" => 1}

    assert runs_count() == before + 2
    for _ <- 1..3, do: assert_received({:ran, _, _})
    refute_received {:ran, _, _}
    assert Repo.get!(Event, directive.id).last_error =~ "directives"
  end

  test "manual replay records an attempt without scheduling a retry" do
    ep = inbound_endpoint_fixture(handler: "flaky_action")
    ev = inbound_event_fixture(ep, event_type: "fail", raw_body: "{}")
    before = runs_count()

    assert ProcessJob.run(%{"ids" => [ev.id], "manual" => true}) == %{"failed" => 1}
    assert runs_count() == before

    assert [%Attempt{manual: true, outcome: :failed}] =
             Repo.all(from a in Attempt, where: a.event_id == ^ev.id)

    assert Repo.get!(Event, ev.id).attempt_count == 0
  end

  defmodule Undescribed do
    use Jido.Action, name: "undescribed", schema: []
    use GoodBase.Webhooks.Inbound.Action, key: "undescribed"
    @impl Jido.Action
    def run(_params, _context), do: {:ok, %{}}
  end

  defmodule InstallationWithPermissions do
    use Jido.Action, name: "inst_perms", description: "x", schema: []
    use GoodBase.Webhooks.Inbound.Action, key: "inst_perms", permissions: ["members:view"]
    @impl Jido.Action
    def run(_params, _context), do: {:ok, %{}}
  end

  defmodule AccountAction do
    use Jido.Action, name: "acct_action", description: "x", schema: []

    use GoodBase.Webhooks.Inbound.Action,
      key: "acct_action",
      scope: :account,
      permissions: ["fixture:view"]

    @impl Jido.Action
    def run(_params, _context), do: {:ok, %{}}
  end

  defmodule UnsafePermissionAction do
    use Jido.Action, name: "unsafe_perm_action", description: "x", schema: []

    use GoodBase.Webhooks.Inbound.Action,
      key: "unsafe_perm_action",
      scope: :account,
      permissions: ["members:view"]

    @impl Jido.Action
    def run(_params, _context), do: {:ok, %{}}
  end

  defmodule ZoiInput do
    defstruct [:email, :role]
  end

  defmodule ZoiObjectAction do
    use Jido.Action,
      name: "zoi_object_action",
      description: "Zoi object input",
      schema: Zoi.object(%{email: Zoi.string(), role: Zoi.string() |> Zoi.default("member")})

    use GoodBase.Webhooks.Inbound.Action, key: "zoi_object_action"

    @impl Jido.Action
    def run(params, _context) do
      send(self(), {:zoi_object, params})
      {:ok, %{}}
    end
  end

  defmodule CoercedZoiStructAction do
    use Jido.Action,
      name: "coerced_zoi_struct_action",
      description: "Coerced Zoi struct input",
      schema:
        Zoi.struct(
          ZoiInput,
          %{email: Zoi.string(), role: Zoi.string() |> Zoi.default("member")},
          coerce: true
        )

    use GoodBase.Webhooks.Inbound.Action, key: "coerced_zoi_struct_action"

    @impl Jido.Action
    def run(params, _context) do
      send(self(), {:zoi_struct, params})
      {:ok, %{}}
    end
  end

  defmodule UncoercedZoiStructAction do
    use Jido.Action,
      name: "uncoerced_zoi_struct_action",
      description: "Uncoerced Zoi struct input",
      schema: Zoi.struct(ZoiInput, %{email: Zoi.string()})

    use GoodBase.Webhooks.Inbound.Action, key: "uncoerced_zoi_struct_action"

    @impl Jido.Action
    def run(_params, _context), do: {:ok, %{}}
  end

  defmodule JsonSchemaAction do
    use Jido.Action,
      name: "json_schema_action",
      description: "x",
      schema: %{"type" => "object", "properties" => %{"a" => %{"type" => "string"}}}

    use GoodBase.Webhooks.Inbound.Action, key: "json_schema_action"

    @impl GoodBase.Webhooks.Inbound.Action
    def transform(_event), do: {:ok, %{}}

    @impl Jido.Action
    def run(_params, _context), do: {:ok, %{}}
  end

  test "the catalog rejects invalid action declarations at startup" do
    prev_services = Application.get_env(:goodbase, GoodBase.ServiceAccounts)

    Application.put_env(
      :goodbase,
      GoodBase.ServiceAccounts,
      Keyword.put(prev_services || [], :safe_permissions, ["fixture:view"])
    )

    on_exit(fn ->
      if prev_services,
        do: Application.put_env(:goodbase, GoodBase.ServiceAccounts, prev_services),
        else: Application.delete_env(:goodbase, GoodBase.ServiceAccounts)
    end)

    for {handler, message} <- [
          {Undescribed, "description"},
          {InstallationWithPermissions, "take no :permissions"},
          {UnsafePermissionAction, "safe_permissions"},
          {AccountAction, "ExecutionResolver registered"},
          {UncoercedZoiStructAction, "coerce: true"},
          {JsonSchemaAction, "JSON Schema"}
        ] do
      Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound, handlers: [handler])
      error = assert_raise ArgumentError, &Catalog.validate!/0
      assert error.message =~ message
      assert error.message =~ handler.key()
    end
  end

  test "Zoi object and coerced Zoi struct schemas run end-to-end" do
    event = %{
      id: Ecto.UUID.generate(),
      endpoint_id: Ecto.UUID.generate(),
      account_id: nil,
      external_id: nil,
      event_type: "zoi.created",
      received_at: DateTime.utc_now(),
      payload: %{"email" => "ada@example.org", "extra" => "dropped"}
    }

    assert :ok == ZoiObjectAction.handle_event(event)
    assert_received {:zoi_object, %{email: "ada@example.org", role: "member"}}

    assert :ok == CoercedZoiStructAction.handle_event(event)
    assert_received {:zoi_struct, %{email: "ada@example.org", role: "member"}}
  end

  describe "fields/1" do
    test "supports keyword, Zoi object, coerced Zoi struct and empty schemas" do
      assert Action.fields([]) == {:ok, []}
      assert Action.fields(email: [type: :string]) == {:ok, [{"email", :email}]}

      assert {:ok, pairs} = Action.fields(Zoi.object(%{"raw" => Zoi.any(), email: Zoi.string()}))
      assert Enum.sort(pairs) == [{"email", :email}, {"raw", "raw"}]

      assert {:ok, [{"email", :email}]} =
               Action.fields(Zoi.struct(ZoiInput, %{email: Zoi.string()}, coerce: true))
    end

    test "rejects ambiguous, wildcard, uncoerced Zoi struct and unvalidated shapes" do
      both = Zoi.object(%{:email => Zoi.string(), "email" => Zoi.string()})
      assert {:error, _} = Action.fields(both)

      union = Zoi.union([Zoi.object(%{a: Zoi.string()}), Zoi.object(%{b: Zoi.string()})])
      assert {:error, _} = Action.fields(union)

      assert {:error, message} = Action.fields(Zoi.struct(ZoiInput, %{email: Zoi.string()}))
      assert message =~ "coerce: true"

      assert {:error, _} = Action.fields(%{"type" => "object", "properties" => %{"a" => %{}}})
      assert {:error, _} = Action.fields(Zoi.string())
      assert {:error, _} = Action.fields(*: [type: :any])
    end
  end
end
