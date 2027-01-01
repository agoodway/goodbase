defmodule GoodBase.RuntimeWeb.ApiRouterTest do
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog
  import GoodBase.AccountsFixtures
  import Plug.Conn
  import OpenApiSpex.TestAssertions, only: [assert_schema: 3]
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Accounts, RateLimit, Repo}
  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.Oauth.GrantLifecycle
  alias GoodBase.Runtime.Fixtures
  alias GoodBase.Runtime.Observation.Emitter.Context
  alias GoodBase.Runtime.Production.Access.Lease
  alias GoodBase.Runtime.Production.{Audit, EventBuffer, Fields, IncidentService, Policy, Reads}
  alias GoodBase.Runtime.Production.Audit.Admission
  alias GoodBase.Runtime.Production.Directory.Storage
  alias GoodBase.Runtime.Production.Storage.{AccessEvent, Approval, Incident, PolicyPin}
  alias GoodBase.Runtime.ProductionReader
  alias GoodBase.RuntimeWeb.Request
  alias GoodBaseWeb.{ApiSpec, Endpoint}

  @prefix "/api/v1/runtime/production"

  setup do
    Admission.init()
    owner = Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Sandbox.stop_owner(owner) end)
    :ok
  end

  defp request(path, token \\ nil) do
    conn =
      Plug.Test.conn(:get, "https://localhost" <> @prefix <> path)
      |> put_req_header("x-runtime-reason", "investigation")
      |> put_req_header("x-runtime-deployment", "test")

    if token do
      conn
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("x-goodbase-account", Process.get(:slug, "acme"))
    else
      conn
    end
  end

  defp api(token, path) do
    %{request("", token) | request_path: "/api/v1/" <> path, path_info: ["api", "v1", path]}
  end

  defp window do
    to = %{DateTime.utc_now(:second) | second: 0}

    %{
      "operation" => "members.invite",
      "revision" => "1",
      "build" => "build+1",
      "from" => to |> DateTime.add(-3600) |> DateTime.to_iso8601(),
      "to" => DateTime.to_iso8601(to)
    }
  end

  defp examples(args), do: "/operation-examples?" <> URI.encode_query(args)

  defp unknown_token, do: Base.encode16(:crypto.strong_rand_bytes(32))

  defp call(conn) do
    result = Endpoint.call(conn, Endpoint.init([]))
    assert get_resp_header(result, "cache-control") == ["no-store"]
    result
  end

  defp read(path, token, fixture \\ nil) do
    body = read_envelope(path, token, "RuntimeProductionResponse")
    if fixture, do: assert(stable_fields(body) == stable_fields(fixture(fixture)))
    body["data"]
  end

  defp fixture(name) do
    root = Path.expand("../../../../../../contracts/fixtures/production", __DIR__)
    Path.join(root, name <> ".json") |> File.read!() |> Jason.decode!()
  end

  defp read_envelope(path, token, schema) do
    result = call(request(path, token))
    assert result.status == 200, result.resp_body
    body = Jason.decode!(result.resp_body)
    assert_schema(body, schema, ApiSpec.spec(:upstream))
    assert body["profile"] == "production"
    refute result.resp_body =~ "canary"
    refute result.resp_body =~ token

    [attempt, terminal] =
      Repo.all(from(e in AccessEvent, where: e.request_id == ^body["request_id"], order_by: e.at))

    assert attempt.disposition == :attempt
    assert Atom.to_string(terminal.disposition) == body["status"]
    assert terminal.bytes == byte_size(result.resp_body)
    body
  end

  defp stable_fields(map) when is_map(map) do
    Map.new(map, fn
      {"duration_ms", ms} when is_integer(ms) and ms >= 0 -> {"duration_ms", :elapsed}
      {"next_cursor", token} when is_binary(token) -> {"next_cursor", :cursor}
      {key, value} -> {key, stable_fields(value)}
    end)
  end

  defp stable_fields(list) when is_list(list), do: Enum.map(list, &stable_fields/1)

  defp stable_fields(value) when is_binary(value) do
    cond do
      value =~ ~r/^obs_[0-9a-f]{32}_[0-9a-f]{32}$/ -> :observation_id
      value =~ ~r/^(ep|ev|req|ri|inc|rev)_[0-9a-f]{32}$/ -> String.split(value, "_") |> hd()
      match?({:ok, _, 0}, DateTime.from_iso8601(value)) -> :utc
      true -> value
    end
  end

  defp stable_fields(value), do: value

  test "unpublished boot always returns an opaque 404 before auth or discovery" do
    refute Process.whereis(Reads)

    for path <- [
          "/nodes",
          "/nodes/bad/observations",
          "/nodes/bad/observations/id",
          "/incidents",
          "/incidents/id",
          "/operation-examples"
        ] do
      assert %{status: 404, resp_body: ""} = call(request(path <> "?server=canary"))
    end

    assert Repo.all(AccessEvent) == []
  end

  test "only six account GETs appear in upstream and none in product" do
    paths = fn scope ->
      Enum.filter(ApiSpec.spec(scope).paths, fn {name, _} ->
        String.starts_with?(name, @prefix)
      end)
    end

    assert paths.(:app) == []
    upstream = paths.(:upstream)
    assert length(upstream) == 6

    for {_, item} <- upstream do
      assert item.get.extensions["x-access"] == %{
               "superadmin_login" => true,
               "permission" => nil,
               "scope" => "api:read"
             }

      assert Enum.all?([:put, :patch, :post, :delete], &is_nil(Map.get(item, &1)))
    end
  end

  test "only operation examples use their dedicated response and reason" do
    for {path, item} <- ApiSpec.spec(:upstream).paths, String.starts_with?(path, @prefix) do
      examples? = path == @prefix <> "/operation-examples"
      schema = item.get.responses[200].content["application/json"].schema

      name =
        if examples?, do: "RuntimeOperationExamplesResponse", else: "RuntimeProductionResponse"

      assert schema."$ref" == "#/components/schemas/" <> name

      reason = Enum.find(item.get.parameters, &(&1.name == :"X-Runtime-Reason"))

      assert reason.schema.enum ==
               if(examples?, do: ["investigation"], else: ~w(incident investigation verification))
    end
  end

  test "operation examples keep the original window strings and convert only the limit" do
    args = window()

    for {extra, parsed} <- [
          {%{}, %{}},
          {%{"limit" => "25", "cursor" => "abc_-9"}, %{"limit" => 25, "cursor" => "abc_-9"}},
          {%{"operation" => "orders.checkout", "revision" => "2", "outcome" => "accepted"},
           %{"operation" => "orders.checkout", "revision" => "2", "outcome" => "accepted"}}
        ] do
      conn = request(examples(Map.merge(args, extra)))
      expected = Map.merge(args, parsed)
      assert {:ok, read, ^expected} = Request.parse(conn, :operation_examples, %{})

      assert read == %{
               deployment: "test",
               reason: :investigation,
               operation: :operation_examples,
               runtime_id: nil
             }
    end
  end

  test "operation examples reject every query outside the closed window contract" do
    args = window()
    valid = examples(args)
    assert {:ok, _, _} = Request.parse(request(valid), :operation_examples, %{})
    {:ok, to, 0} = DateTime.from_iso8601(args["to"])
    at = &(to |> DateTime.add(&1) |> DateTime.to_iso8601())

    changed = [
      %{"operation" => ""},
      %{"operation" => "Members.invite"},
      %{"operation" => "members..invite"},
      %{"operation" => String.duplicate("a", 81)},
      %{"revision" => "0"},
      %{"revision" => "01"},
      %{"revision" => "1a"},
      %{"revision" => "2147483648"},
      %{"outcome" => ""},
      %{"outcome" => "Success"},
      %{"build" => ""},
      %{"build" => "unknown"},
      %{"build" => "a/b"},
      %{"build" => <<255>>},
      %{"from" => at.(-3599)},
      %{"from" => args["to"]},
      %{"from" => at.(-8 * 86_400)},
      %{"from" => String.replace(args["from"], "Z", "+00:00")},
      %{"from" => String.replace(args["from"], "T", " ")},
      %{"to" => at.(120)},
      %{"limit" => "0"},
      %{"limit" => "26"},
      %{"limit" => "01"},
      %{"cursor" => ""},
      %{"cursor" => "a.b"},
      %{"action" => "save"}
    ]

    assert {:ok, _, filters} =
             Request.parse(request(examples(Map.delete(args, "build"))), :operation_examples, %{})

    refute is_map_key(filters, "build")

    invalid =
      for(change <- changed, do: examples(Map.merge(args, change))) ++
        for(key <- Map.keys(args) -- ["build"], do: examples(Map.delete(args, key))) ++
        for suffix <- ~w(&build=other &%62uild=other &limit=1&limit=1 &limit=%zz &cursor=% &%6=1) do
          valid <> suffix
        end ++
        [String.replace(valid, "build%2B1", "build%2"), String.replace(valid, "%2B", "+")]

    for path <- invalid do
      assert {:error, 400} == Request.parse(request(path), :operation_examples, %{}), path
    end
  end

  test "operation examples require HTTPS, GET and the investigation reason" do
    conn = request(examples(window()))

    for reason <- ~w(incident verification other) do
      changed = put_req_header(conn, "x-runtime-reason", reason)
      assert {:error, 400} = Request.parse(changed, :operation_examples, %{})
    end

    missing = delete_req_header(conn, "x-runtime-reason")
    assert {:error, 400} = Request.parse(missing, :operation_examples, %{})
    assert {:error, 403} = Request.parse(%{conn | scheme: :http}, :operation_examples, %{})
    assert {:error, 403} = Request.parse(%{conn | method: "HEAD"}, :operation_examples, %{})
  end

  defmodule Unpublish do
    @behaviour Plug
    @impl true
    def init(opts), do: opts
    @impl true
    def call(conn, _) do
      Process.unregister(Reads)
      conn
    end
  end

  defmodule Halt do
    @behaviour Plug
    @impl true
    def init(opts), do: opts
    @impl true
    def call(conn, _), do: conn |> send_resp(200, "canary") |> halt()
  end

  defp with_authenticated_plug(plug) do
    previous = Application.get_env(:goodbase_web, :api_authenticated_plugs, [])
    on_exit(fn -> Application.put_env(:goodbase_web, :api_authenticated_plugs, previous) end)
    Application.put_env(:goodbase_web, :api_authenticated_plugs, runtime_test: plug)
  end

  describe "published boot" do
    setup :boot

    test "real history and incident reads share the captured save and return measured populations",
         c do
      stage(c)
      assert [%{"runtime_id" => node}] = read("/nodes?limit=1", c.token, "nodes")["nodes"]
      assert node == c.node
      path = "/nodes/#{node}/observations"

      assert [summary] =
               read(path <> "?action=save&limit=1", c.token, "observations")["observations"]

      obs = summary["observation_id"]
      detail = read(path <> "/" <> obs, c.token, "observation")
      assert detail["db"]["observed_queries"] == 1
      assert detail["db"]["query_samples"] == 1
      assert detail["db"]["query_time_us"] == 100
      assert detail["db"]["total_samples"] == 1
      assert detail["db"]["total_time_us"] == 120
      assert detail["db"]["queue_samples"] == 0
      assert is_nil(detail["db"]["queue_time_us"])
      assert detail["db"]["decode_samples"] == 0
      assert is_nil(detail["db"]["decode_time_us"])

      assert [incident] =
               read("/incidents?action=save&limit=1", c.token, "incidents")["incidents"]

      sealed = read("/incidents/" <> incident["incident_id"], c.token, "incident")
      assert sealed["observation_id"] == obs
      assert sealed["db"]["query_time_us"] == 100
      assert length(sealed["events"]) == 3
    end

    test "a retained example search distinguishes an audited empty page from failed delivery",
         c do
      filters = window()
      path = examples(filters)
      result = call(request(path, c.token))
      assert result.status == 200, result.resp_body
      body = Jason.decode!(result.resp_body)
      assert_schema(body, "RuntimeOperationExamplesResponse", ApiSpec.spec(:upstream))
      assert stable_fields(body) == stable_fields(fixture("operation_examples"))
      assert body["data"]["examples"] == []
      assert body["data"]["requested"] == [filters["from"], filters["to"]]
      assert body["status"] == "partial"
      terminal = Repo.get_by!(AccessEvent, request_id: body["request_id"], disposition: :partial)
      assert terminal.operation == :operation_examples
      assert terminal.bytes == byte_size(result.resp_body)

      Repo.query!(
        "ALTER TABLE runtime_access_events ADD CONSTRAINT reject_examples CHECK (disposition <> 'partial') NOT VALID"
      )

      capture_log(fn ->
        failed = call(request(path, c.token))
        assert failed.status == 503
        refute failed.resp_body =~ "searchable"
      end)
    end

    test "retained examples page over HTTP in the shape the CLI decodes", c do
      filters = Map.put(window(), "limit", "1")
      {:ok, to, 0} = DateTime.from_iso8601(filters["to"])
      older = seal_invitation(c, DateTime.add(to, -40))
      newer = seal_invitation(c, DateTime.add(to, -30))
      page = &read_envelope(examples(&1), c.token, "RuntimeOperationExamplesResponse")
      fixture = fixture("operation_examples_page")

      first = page.(filters)
      assert stable_fields(first) == stable_fields(fixture)
      assert [example] = first["data"]["examples"]
      assert example["incident_id"] == newer.id
      assert example["operation"] == newer.evidence["operation"]

      last = page.(Map.put(filters, "cursor", first["next_cursor"]))
      assert stable_fields(last) == stable_fields(%{fixture | "next_cursor" => nil})
      assert [example] = last["data"]["examples"]
      assert example["incident_id"] == older.id
      assert example["operation"] == older.evidence["operation"]
      assert last["as_of"] == first["as_of"]
    end

    test "unauthenticated requests use isolated denial accounting before send" do
      conn =
        request("/nodes")
        |> register_before_send(fn result ->
          assert_sample("unauthenticated")
          result
        end)

      assert %{status: 401, halted: true} = call(conn)
    end

    test "rejected tokens share a bounded sample and leave authenticated capacity intact", c do
      for _ <- 1..4 do
        assert %{status: 401} = call(request("/nodes", unknown_token()))
      end

      assert [[1]] =
               Repo.query!(
                 "SELECT max(n) FROM (SELECT count(*) n FROM runtime_ingress_denials GROUP BY hour_utc) counts"
               ).rows

      assert Repo.all(AccessEvent) == []
      assert :ok = Audit.ready()
      assert [_] = read("/nodes", c.token)["nodes"]
    end

    test "a per-peer burst is shed before authentication or audit writes", c do
      results = for _ <- 1..65, do: call(request("/nodes", "bad")).status
      assert 429 in results
      assert Repo.all(AccessEvent) == []
      assert %{status: 200} = call(%{request("/nodes", c.token) | remote_ip: {192, 0, 2, 1}})
    end

    test "a well-formed unknown token cannot disclose an incident or its target" do
      token = unknown_token()
      id = Context.id("inc_")

      log =
        capture_log(fn ->
          result = call(request("/incidents/" <> id, token))
          assert result.status == 401
          refute result.resp_body =~ token
          refute result.resp_body =~ id
        end)

      refute log =~ token
      assert_sample("unauthenticated")
      assert Enum.all?(Repo.all(AccessEvent), &is_nil(&1.incident_id))
    end

    test "unknown IDs return a static error without reflecting the lookup", c do
      for path <- [
            "/incidents/" <> Context.id("inc_"),
            "/nodes/#{c.node}/observations/" <> Context.id(Context.id("obs_") <> "_")
          ] do
        result = call(request(path, c.token))
        assert result.status == 404
        assert Jason.decode!(result.resp_body) == %{"error" => %{"code" => "not_found"}}
      end
    end

    test "general API rate limiter cannot exhaust the evidence ledger", c do
      config = Application.fetch_env!(:goodbase, RateLimit)
      RateLimit.reset()

      on_exit(fn ->
        Application.put_env(:goodbase, RateLimit, config)
        RateLimit.reset()
      end)

      Application.put_env(
        :goodbase,
        RateLimit,
        Keyword.merge(config, enabled: true, buckets: [api: [window_seconds: 60, limit: 1]])
      )

      accounts = c.token |> api("accounts") |> delete_req_header("x-goodbase-account")
      assert %{status: 200} = Endpoint.call(accounts, Endpoint.init([]))
      result = call(request("/nodes", c.token))
      assert result.status == 429
      assert [_] = get_resp_header(result, "retry-after")
      assert_sample("rate_limited")
    end

    test "secure ingress and closed schemas reject conflicting or ambiguous input", c do
      nodes = request("/nodes", c.token)

      for conn <- [
            delete_req_header(nodes, "x-runtime-deployment"),
            put_req_header(nodes, "x-runtime-reason", "canary"),
            put_req_header(nodes, "x-runtime-server", "other"),
            %{nodes | req_headers: [{"x-goodbase-account", c.account.slug} | nodes.req_headers]},
            put_req_header(nodes, "x-goodbase-account", String.duplicate("a", 4096)),
            %{nodes | req_headers: [{"x-runtime-reason", "incident"} | nodes.req_headers]},
            request("/nodes?limit=1&%6cimit=2", c.token),
            request("/nodes?cursor=abc", c.token),
            request("/nodes?limit=26", c.token),
            request("/nodes/#{c.node}/observations?node=other", c.token),
            request("/incidents?cursor=" <> String.duplicate("a", 2049), c.token),
            request("/incidents?server=canary", c.token),
            request("/incidents/#{Context.id("inc_")}?limit=1", c.token)
          ] do
        assert %{status: 400, resp_body: ""} = call(conn)
      end

      assert %{status: 403} = call(%{nodes | scheme: :http})
      assert %{status: 406} = call(put_req_header(nodes, "accept", "text/html"))

      assert %{status: 401} =
               call(%{
                 nodes
                 | req_headers: [{"authorization", "Bearer canary"} | nodes.req_headers]
               })

      assert_sample("unauthenticated")
      assert_sample("invalid_request")
      assert_sample("forbidden")
    end

    test "operation examples deny bad input, callers and accounts without releasing data", c do
      path = examples(window())
      valid = request(path, c.token)

      for conn <- [
            request("/operation-examples", c.token),
            request(path <> "&limit=%zz", c.token),
            put_req_header(valid, "x-runtime-reason", "incident")
          ] do
        assert %{status: 400, resp_body: ""} = call(conn)
      end

      assert %{status: 403} = call(%{valid | scheme: :http})
      assert %{status: 401} = call(request(path))
      assert %{status: 401} = call(request(path, unknown_token()))

      other = oauth_access_token_fixture(c.user, scopes: ["api:read"])
      assert %{status: 403} = call(request(path, other))

      service = service_account_api_key_fixture(c.account, permissions: ["files:view"])
      alone = delete_req_header(request(path, service), "x-goodbase-account")
      assert %{status: 403} = call(alone)

      lose(:revoked_approval, c)
      assert %{status: 403} = call(valid)
      refute Repo.exists?(from(e in AccessEvent, where: e.disposition in [:complete, :partial]))
    end

    test "an unapproved superadmin login and a stale policy release no data", c do
      other = oauth_access_token_fixture(c.user, scopes: ["api:read"])

      assert %{status: 403} = call(request("/nodes", other))
      assert_denial(:forbidden)
      Repo.delete_all(PolicyPin)
      result = call(request("/nodes", c.token))
      assert result.status == 503
      assert Jason.decode!(result.resp_body) == %{"error" => %{"code" => "policy_unavailable"}}
    end

    test "the account header is required and must name an approved account", c do
      nodes = request("/nodes", c.token)
      missing = call(delete_req_header(nodes, "x-goodbase-account"))
      assert missing.status == 400

      assert Jason.decode!(missing.resp_body) ==
               %{"errors" => %{"detail" => "Missing X-Goodbase-Account header"}}

      {:ok, foreign} = Accounts.create_account_with_owner(%{name: "Foreign"}, user_fixture())
      {:ok, second} = Accounts.create_account_with_owner(%{name: "Second"}, c.user)
      assert %{status: 404} = call(put_req_header(nodes, "x-goodbase-account", "missing"))

      for other <- [foreign, second] do
        result = call(put_req_header(nodes, "x-goodbase-account", other.slug))
        assert result.status == 403
      end

      assert [_] = read("/nodes", c.token)["nodes"]
    end

    test "the account's owner is refused, and learns nothing about other accounts", c do
      owner = oauth_access_token_fixture(c.owner, scopes: ["api:read"])
      answer = call(request("/nodes", owner))
      assert answer.status == 403

      unknown = call(put_req_header(request("/nodes", owner), "x-goodbase-account", "missing"))
      assert {unknown.status, unknown.resp_body} == {answer.status, answer.resp_body}
    end

    test "an approved login gets nothing else from the account", c do
      assert [_] = read("/nodes", c.token)["nodes"]

      owner = oauth_access_token_fixture(c.owner, scopes: ["api:read"])
      assert %{status: 200} = Endpoint.call(api(owner, "me"), Endpoint.init([]))
      assert %{status: 404} = Endpoint.call(api(c.token, "me"), Endpoint.init([]))
    end

    test "service accounts and admin keys are refused", c do
      {_, admin} = admin_api_key_fixture(superadmin_fixture(), cross_account: true)

      for service <- [
            service_account_api_key_fixture(c.account, permissions: ["files:view"]),
            service_account_access_token_fixture(c.account, permissions: ["files:view"])
          ] do
        alone = delete_req_header(request("/nodes", service), "x-goodbase-account")
        assert %{status: 403} = call(alone)
        assert %{status: 400} = call(request("/nodes", service))
      end

      assert %{status: 403} = call(request("/nodes", admin))
      refute Repo.exists?(from(e in AccessEvent, where: e.disposition in [:complete, :partial]))
    end

    for {loss, status} <- [
          revoked_grant: 401,
          new_generation: 401,
          expired_token: 401,
          unconfirmed_user: 401,
          suspended_account: 404,
          lost_superadmin: 403,
          revoked_approval: 403,
          expired_approval: 403
        ] do
      test "access ends with #{status} after: #{loss}", c do
        assert [_] = read("/nodes", c.token)["nodes"]
        lose(unquote(loss), c)
        result = call(request("/nodes", c.token))
        assert result.status == unquote(status)
        refute result.resp_body =~ c.node
      end
    end

    test "a token with more than read access is refused even when its login is approved", c do
      both = ["api:read", "api:write"]
      update(c.access.grant, scopes: both)
      update(c.access.row, scope: Enum.join(both, " "))
      assert %{status: 403} = call(request("/nodes", c.token))
      assert_denial(:forbidden)
    end

    test "a database failure answers 503, not 401", c do
      log =
        capture_log(fn ->
          Repo.transaction(fn ->
            Repo.query!("ALTER TABLE oauth_api_grants RENAME TO oauth_api_grants_gone")
            result = call(request("/nodes", c.token))
            assert result.status == 503

            assert Jason.decode!(result.resp_body) ==
                     %{"errors" => %{"detail" => "Authorization unavailable"}}

            Repo.rollback(:restore)
          end)
        end)

      refute log =~ c.token
    end

    test "a database failure while the account is selected answers 503 and is recorded", c do
      # An empty temporary table hides the real one from this connection only.
      Repo.query!("CREATE TEMP TABLE accounts ()")
      Repo.query!("DISCARD PLANS")
      result = call(request("/nodes", c.token))
      assert result.status == 503

      assert Jason.decode!(result.resp_body) ==
               %{"errors" => %{"detail" => "Authorization unavailable"}}

      assert Repo.exists?(from(e in AccessEvent, where: e.reason == :store_unavailable))
      refute Repo.exists?(from(e in AccessEvent, where: e.disposition in [:complete, :partial]))
    end

    test "a continuation stays bound to its filters and original boot", c do
      stage(c)
      stage(c)
      path = "/nodes/#{c.node}/observations?limit=1"
      page = call(request(path, c.token))
      assert page.status == 200
      first = Jason.decode!(page.resp_body)
      cursor = first["next_cursor"]
      assert is_binary(cursor)
      next = path <> "&cursor=" <> cursor
      second = read(next, c.token)
      refute second["observations"] == first["data"]["observations"]
      assert %{status: 400} = call(request(next <> "&action=save", c.token))
    end

    test "unpublishing during authentication does not reroute an admitted request", c do
      with_authenticated_plug(Unpublish)
      assert [%{"runtime_id" => node}] = read("/nodes", c.token)["nodes"]
      assert node == c.node
      assert %{status: 404, resp_body: ""} = call(request("/nodes", c.token))
    end

    test "a successful halt before the controller cannot release bytes", c do
      with_authenticated_plug(Halt)
      assert %{status: 503, resp_body: "", halted: true} = call(request("/nodes", c.token))

      assert_sample("store_unavailable")
    end

    test "attempt failure blocks reads independently of anonymous denials", c do
      Repo.query!(
        "ALTER TABLE runtime_access_events ADD CONSTRAINT reject_attempt CHECK (disposition <> 'attempt') NOT VALID"
      )

      log =
        capture_log(fn ->
          assert %{status: 401} = call(request("/nodes"))
          assert %{status: 503, resp_body: ""} = call(request("/nodes", c.token))
        end)

      assert log =~ "Runtime audit unavailable"
      assert Repo.all(AccessEvent) == []
    end

    test "a failed terminal insert suppresses the sealed response", c do
      stage(c)

      Repo.query!(
        "ALTER TABLE runtime_access_events ADD CONSTRAINT reject_success CHECK (disposition NOT IN ('complete','partial')) NOT VALID"
      )

      log =
        capture_log(fn ->
          result = call(request("/nodes/#{c.node}/observations", c.token))
          assert result.status == 503
          refute result.resp_body =~ "obs_"
        end)

      refute log =~ c.token
      refute log =~ "canary"
      assert log =~ "Runtime audit unavailable"
    end
  end

  defp lose(:revoked_grant, c) do
    {:ok, :ok} = GrantLifecycle.reduce(Scope.for_user(c.user), c.access.client.id, [])
  end

  defp lose(:new_generation, c), do: update(c.access.grant, generation: 2)
  defp lose(:expired_token, c), do: update(c.access.row, expires_at: 0)
  defp lose(:unconfirmed_user, c), do: update(c.user, confirmed_at: nil)
  defp lose(:suspended_account, c), do: update(c.account, status: :suspended)
  defp lose(:lost_superadmin, c), do: {:ok, _} = Accounts.set_superadmin(c.user, false)

  defp lose(:revoked_approval, c),
    do: Repo.delete!(Repo.get_by!(Approval, grant_id: c.access.grant.id))

  defp lose(:expired_approval, c),
    do: ProductionReader.approve(c.access, c.account, DateTime.add(DateTime.utc_now(), -60), 60)

  defp update(struct, attrs), do: Repo.update!(Ecto.Changeset.change(struct, attrs))

  defp assert_sample(reason) do
    assert Repo.all(AccessEvent) == []

    assert [[id]] =
             Repo.query!(
               "SELECT request_id FROM runtime_ingress_denials WHERE reason = $1 LIMIT 1",
               [reason]
             ).rows

    assert Fields.id?(id, "req_")
  end

  defp assert_denial(reason) do
    [a, b] = Enum.sort_by(Repo.all(AccessEvent), & &1.at, DateTime)
    assert a.disposition == :attempt
    assert a.request_id == b.request_id
    assert b.disposition == :denied
    assert b.reason == reason
    assert is_nil(b.account_id)
    assert is_nil(b.grant_id)
  end

  defp boot(_) do
    n = System.unique_integer([:positive])
    owner = user_fixture()
    {:ok, account} = Accounts.create_account_with_owner(%{name: "API #{n}"}, owner)
    Process.put(:slug, account.slug)
    access = ProductionReader.reader(user_fixture(), account)
    user = Repo.get!(User, access.grant.user_id)

    rule = %{id: "save-v1", kind: :slow_liveview, action: "save", threshold_ms: 750, link: :off}

    {:ok, policy} =
      Policy.parse(
        enabled: true,
        deployment: "test",
        policy_version: 1,
        accounts: [
          %{id: account.id, rules: [rule], aliases: %{{"Settings", "save"} => "save"}}
        ]
      )

    Repo.insert!(struct!(PolicyPin, Policy.pin(policy)))
    node = Context.id("ri_")
    sources = %{pin: fn -> Storage.pin("test") end, ledger_ready: &Audit.ready/0}
    lease = start_supervised!({Lease, policy: policy, sources: sources})

    buffer =
      start_supervised!(
        {EventBuffer, policy: policy, lease: lease, runtime_id: node, grace_ms: 0}
      )

    {:ok, binding} = EventBuffer.bind(buffer, account.id)

    opts = [
      policy: policy,
      buffer: buffer,
      runtime_id: node,
      release_id: "release",
      cursor_key: :crypto.strong_rand_bytes(32)
    ]

    incidents = start_supervised!({IncidentService, opts ++ [lease: lease]})

    server =
      start_supervised!({Reads, opts ++ [incidents: &IncidentService.read(incidents, &1, &2)]})

    :ok = Reads.heartbeat(server, lease)
    Process.register(server, Reads)

    %{
      token: access.token,
      user: user,
      owner: owner,
      account: account,
      access: access,
      node: node,
      binding: binding,
      scope: %{deployment: "test", runtime_id: node, account_id: account.id, epoch: binding.epoch}
    }
  end

  # A sealed row, because a captured one could not complete in an already closed minute.
  defp seal_invitation(c, at) do
    completed = %{at | microsecond: {123_456, 6}}
    triggered = DateTime.add(completed, 100, :millisecond)
    stamp = DateTime.to_iso8601(triggered)
    trigger = Context.id("ev_")
    "ep_" <> hex = epoch = Context.id("ep_")

    evidence = %{
      "revision" => Context.id("rev_"),
      "duration_us" => 1_000_000,
      "threshold_us" => 750_000,
      "db" => %{
        "observed_queries" => 0,
        "timed_queries" => 0,
        "query_time_us" => 0,
        "repeated" => nil
      },
      "coverage" => %{
        "requested" => [stamp, stamp],
        "observed" => [stamp, stamp],
        "observation_end" => true,
        "gaps" => [],
        "sources" => %{"db" => "complete", "liveview" => "complete", "trace" => "disabled"},
        "complete" => true,
        "omitted" => 0,
        "truncated" => false
      },
      "events" => [
        %{
          "event_id" => trigger,
          "seq" => "1",
          "kind" => "lv.event",
          "phase" => "stop",
          "at" => stamp,
          "duration_us" => 1_000_000
        }
      ],
      "operation" => %{
        "status" => "complete",
        "name" => "members.invite",
        "revision" => 1,
        "build_id" => "build+1",
        "duration_us" => 940_000,
        "outcome" => "success",
        "completed_at" => DateTime.to_iso8601(completed)
      }
    }

    %Incident{
      id: Context.id("inc_"),
      deployment: "test",
      account_id: c.account.id,
      generation: 1,
      runtime_id: c.node,
      release_id: "release",
      epoch: epoch,
      root_id: Context.id("root_"),
      rule_id: "save-v1",
      action: "save",
      observation_id: Context.id("obs_" <> hex <> "_"),
      trigger_event_id: trigger,
      triggered_at: triggered,
      expires_at: DateTime.add(triggered, 86_400),
      reserved_at: triggered,
      pending_until: DateTime.add(triggered, 10),
      reserved_bytes: 49_152,
      projection: "prod-operation-v1"
    }
    |> Repo.insert!()
    |> update(
      state: :sealed,
      sealed_at: DateTime.add(triggered, 1),
      reserved_bytes: nil,
      pending_until: nil,
      evidence: evidence,
      encoded_bytes: byte_size(Jason.encode!(evidence))
    )
  end

  defp stage(c) do
    binding = %{c.binding | anchor_us: c.binding.anchor_us - 1_000_000}
    frame = %{root: Context.id("root_"), span: Context.id("sp_"), emitter: Context.id("em_")}
    source = {:live_view, "Settings", "save"}
    measurements = %{total_time: native(120), query_time: native(100)}
    query = %{type: :ecto_sql_query, repo: Repo, query: "SELECT canary", result: {:ok, "canary"}}

    inputs = [
      {source, :start, nil, nil},
      {:query, measurements, query},
      {source, :stop, 1_000_000, nil}
    ]

    for {input, n} <- Enum.with_index(inputs, 1),
        do: assert(:ok = Fixtures.record(binding, Map.put(frame, :seq, n), input))
  end

  defp native(us), do: System.convert_time_unit(us, :microsecond, :native)
end
