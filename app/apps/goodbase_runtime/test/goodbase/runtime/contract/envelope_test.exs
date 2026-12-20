defmodule GoodBase.Runtime.Contract.EnvelopeTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Contract.Coverage
  alias GoodBase.Runtime.Contract.Envelope
  alias GoodBase.Runtime.Contract.Error
  alias GoodBase.Runtime.Contract.Request

  @root Path.expand("../../../fixtures/wire", __DIR__)
  defp fixture(name), do: @root |> Path.join(name <> ".json") |> File.read!() |> Jason.decode!()
  defp response(name), do: fixture("responses/" <> name)
  defp request(name), do: fixture("requests/" <> name)

  setup do
    hello = request("hello")

    meta = %{
      runtime_id: hello["runtime_id"],
      worktree_id: hello["worktree_id"],
      captured_at: "2026-12-13T15:00:01.180Z",
      duration_ms: 3
    }

    %{meta: meta}
  end

  test "every P1 golden projection reproduces its complete envelope", %{meta: meta} do
    for op <- ["hello" | Request.operations()] do
      expected = response(op)

      assert {:ok, ^expected} =
               Envelope.success(request(op), meta, expected["data"], expected["coverage"]["gaps"])

      assert Error.exit_code(expected) == 0
    end

    overview = response("overview")
    assert {:ok, ^overview} = Envelope.success(request("overview"), meta, overview["data"])
    aggregate = response("discover")
    assert {:ok, ^aggregate} = Envelope.discovery(meta, aggregate["data"])
    assert aggregate["runtime_id"] == nil
  end

  test "selected failures, CLI stale pin and offline invocation match the fixed catalog", %{
    meta: meta
  } do
    for code <- [:busy, :access_denied, :unsupported_version, :stale_instance, :invalid_policy] do
      expected = response(Atom.to_string(code))
      context = if code == :invalid_policy, do: Map.put(meta, :profile, :offline), else: meta
      assert {:error, ^expected} = Envelope.failure(expected["operation"], context, code)
    end

    expected = response("scope_too_broad")
    details = %{"field" => "module", "matched" => 41, "limit" => 16}
    assert {:error, ^expected} = Envelope.failure("trace.plan", meta, :scope_too_broad, details)
    assert Error.exit_code(expected) == 1
  end

  test "malformed details, unknown operations and exception terms never reach error bytes", %{
    meta: meta
  } do
    for details <- [
          %{"field" => "secret"},
          %{"field" => "module", "matched" => 2, "limit" => 16},
          %{"field" => "module", "matched" => 41, "limit" => 16, "secret" => 4}
        ] do
      assert {:error, failure} = Envelope.failure("trace.plan", meta, :scope_too_broad, details)
      assert failure["error"]["code"] in ~w(internal invalid_projection)
      refute Jason.encode!(failure) =~ "secret"
    end

    assert {:error, error} = Envelope.failure("secret", meta, RuntimeError.exception("secret"))
    assert error["operation"] == "unknown"
    assert error["error"]["code"] == "internal"
    refute Jason.encode!(error) =~ "secret"
  end

  test "validate request identity again before release, never substitute data from another generation",
       %{meta: meta} do
    data = response("component")["data"]
    stale = fixture("invalid/stale_request")

    assert {:error, %{"data" => nil, "error" => %{"code" => "stale_instance"}}} =
             Envelope.success(stale, meta, data)

    for bad <- [
          %{meta | duration_ms: -1},
          %{meta | captured_at: "2026-02-30T15:00:00.000Z"},
          %{meta | captured_at: "2026-12-13T15:00:00Z"}
        ] do
      assert {:error, :invalid_context} = Envelope.failure("hello", bad, :disabled)
    end
  end

  test "closed projections reject leaks and invalid shapes throughout the result", %{meta: meta} do
    for op <- ["hello" | Request.operations()] do
      data = response(op)["data"]

      for bad <- [
            Map.put(data, "secret", true),
            Map.delete(data, hd(Map.keys(data))),
            self(),
            %{}
          ] do
        assert_invalid(request(op), meta, bad)
      end
    end

    data = response("component")["data"]

    for bad <- [
          put_in(data, ["metrics", "secret"], 1),
          Map.put(data, "status", "secret"),
          Map.put(data, "id", "web.endpoint"),
          Map.put(data, "process_id", self()),
          Map.put(data, "metrics", %{}),
          put_in(data, ["metrics", "entry_count"], 9_007_199_254_740_992)
        ] do
      assert_invalid(request("component"), meta, bad)
    end

    for row <- [%{"secret" => "secret"}, self(), nil] do
      assert_invalid(
        request("processes"),
        meta,
        Map.put(response("processes")["data"], "processes", [row])
      )
    end

    for v <- [String.duplicate("1", 97), "v1\nsecret", "1.0/secret", "1.0λ"] do
      assert_invalid(
        request("overview"),
        meta,
        Map.put(response("overview")["data"], "elixir_version", v)
      )
    end
  end

  defp assert_invalid(request, meta, bad) do
    assert {:error, %{"error" => %{"code" => "invalid_projection"}, "data" => nil} = failure} =
             Envelope.success(request, meta, bad)

    refute Jason.encode!(failure) =~ "secret"
  end

  test "gap grouping preserves unknown counts, and excess groups retain the truncation signal" do
    gap = %{"section" => "processes", "code" => "process_gone", "count" => 1}

    assert {:ok, %{"gaps" => [%{"count" => 2}], "truncated" => false}} =
             Coverage.project("local_node", [gap, gap])

    assert {:ok, %{"gaps" => [%{"count" => nil}]}} =
             Coverage.project("local_node", [gap, %{gap | "count" => nil}])

    gaps =
      for section <- ~w(nodes processes apps checks),
          code <- ~w(process_gone unavailable reference_limit busy) do
        %{"section" => section, "code" => code, "count" => 1}
      end

    assert {:ok, coverage} =
             Coverage.project("local_node", gaps ++ [%{gap | "code" => "timeout"}])

    assert length(coverage["gaps"]) == 16

    assert List.last(coverage["gaps"]) == %{
             "section" => "other",
             "code" => "other",
             "count" => nil
           }

    assert coverage["truncated"]
    refute coverage["complete"]

    assert {:error, :invalid_projection} =
             Coverage.project("local_node", [%{gap | "section" => "secret"}])
  end

  test "a rejected operation cannot switch profiles or expose an unverified routing pair", %{
    meta: meta
  } do
    for op <- ["incident", "verify.assert", "nodes"] do
      assert {:error, failure} = Envelope.failure(op, meta, :invalid_request)
      assert failure["operation"] == "unknown"
      assert failure["coverage"]["scope"] == "local_node"
      refute Map.has_key?(failure, "profile")
    end

    assert {:error, failure} = Envelope.failure("hello", meta, :identity_mismatch)
    assert is_nil(failure["runtime_id"]) and is_nil(failure["worktree_id"])

    assert {:error, :invalid_context} =
             Envelope.success(
               request("hello"),
               Map.put(meta, :profile, :production),
               response("hello")["data"]
             )
  end

  test "stored production and offline errors omit live routing identities", %{meta: meta} do
    for {op, scope} <- [
          {"incident", "production_incident"},
          {"nodes", "production_directory"},
          {"verify.compare", "offline"}
        ] do
      profile = if scope == "offline", do: :offline, else: :production
      context = Map.put(meta, :profile, profile)
      assert {:error, envelope} = Envelope.failure(op, context, :access_denied)
      assert envelope["coverage"]["scope"] == scope
      assert is_nil(envelope["worktree_id"]) and is_nil(envelope["runtime_id"])
      assert is_nil(envelope["data"])
    end
  end

  test "only transient P1 codes are retryable and verifier status governs completed exits", %{
    meta: meta
  } do
    codes =
      ~w(invalid_request invalid_worktree unsupported_platform disabled not_running ambiguous_instance
      discovery_limit unsafe_endpoint identity_mismatch stale_instance unsupported_version protocol_error
      unknown_component process_gone unsupported scan_limit response_too_large busy timeout disconnected
      unavailable provider_failed invalid_projection internal access_denied)a

    for code <- codes do
      {:error, failure} = Envelope.failure("overview", meta, code)
      error = failure["error"]
      assert error["code"] == Atom.to_string(code)
      assert error["retryable"] == code in [:busy, :timeout, :disconnected, :unavailable]
      assert error["message"] =~ ~r/\A[ -~]{1,160}\z/
      assert Error.exit_code(failure) == 1
    end

    for {status, exit} <- [{"frozen", 0}, {"pass", 0}, {"fail", 1}, {"inconclusive", 3}] do
      op = if status == "frozen", do: "verify.freeze", else: "verify.assert"

      envelope = %{
        "operation" => op,
        "ok" => true,
        "error" => nil,
        "data" => %{"status" => status, "exit_code" => exit}
      }

      assert Error.exit_code(envelope) == exit
      assert Error.exit_code(put_in(envelope, ["data", "exit_code"], 4)) == 4
    end

    assert Error.exit_code(response("invalid_policy")) == 2
    {:error, failure} = Envelope.failure("verify.freeze", meta, :access_denied)
    assert Error.exit_code(failure) == 4
  end
end
