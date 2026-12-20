defmodule GoodBase.Runtime.Contract.RequestTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Contract.Fields
  alias GoodBase.Runtime.Contract.Frame
  alias GoodBase.Runtime.Contract.Request

  @root Path.expand("../../../fixtures/wire", __DIR__)
  defp fixture(name), do: @root |> Path.join(name <> ".json") |> File.read!() |> Jason.decode!()

  setup do
    request = fixture("requests/hello")
    identity = %{runtime_id: request["runtime_id"], worktree_id: request["worktree_id"]}
    %{hello: request, identity: identity}
  end

  test "wire and facade use identical defaults, with transport-only hello", %{
    identity: identity,
    hello: hello
  } do
    assert {:ok, ^hello} = Request.validate(hello, identity)
    assert {:error, :invalid_request} = Request.local("hello", %{}, [], identity)

    for op <- Request.operations() do
      req = fixture("requests/" <> op)

      assert Request.validate(req, identity) ==
               Request.local(op, req["params"], [budget_ms: 750], identity)
    end

    assert {:ok, %{"params" => %{"sort" => "queue", "limit" => 20}, "budget_ms" => 1000}} =
             Request.local("processes", %{}, [], identity)

    assert {:ok, %{"params" => %{"root" => "all", "limit" => 50, "depth" => 1}}} =
             Request.local("supervision", %{}, [], identity)
  end

  test "each routing field is required and compared in full", %{identity: identity, hello: hello} do
    for key <- Map.keys(hello) do
      assert {:error, :invalid_request} = Request.validate(Map.delete(hello, key), identity)
    end

    for {name, code} <- [
          bad_params: :invalid_request,
          unknown_field: :invalid_request,
          stale_request: :stale_instance,
          unsupported_version: :unsupported_version
        ] do
      assert {:error, ^code} = Request.validate(fixture("invalid/#{name}"), identity)
    end

    tree = binary_part(identity.worktree_id, 0, 66) <> "5"

    assert {:error, :identity_mismatch} =
             Request.validate(%{hello | "worktree_id" => tree}, identity)

    assert {:error, :stale_instance} =
             Request.local(
               "overview",
               %{},
               [runtime_id: "ri_" <> String.duplicate("0", 32)],
               identity
             )

    for key <- ["runtime_id", "worktree_id"],
        bad <- [nil, 1, String.upcase(hello[key]), hello[key] <> "\n"] do
      assert {:error, :invalid_request} = Request.validate(Map.put(hello, key, bad), identity)
    end
  end

  test "closed local verbs and options cannot select profiles or inject dispatch state", %{
    hello: hello,
    identity: identity
  } do
    for op <- [
          "discover",
          "observe.start",
          "trace.plan",
          "verify.sample",
          "nodes",
          "diagnose",
          "unknown",
          :process,
          nil
        ] do
      assert {:error, :invalid_request} = Request.validate(%{hello | "operation" => op}, identity)
    end

    for opts <- [
          [profile: :production],
          [context: %{}],
          [budget_ms: 1, budget_ms: 1],
          [:bad],
          [version: 1.0],
          [runtime_id: nil],
          [budget_ms: 0],
          [budget_ms: 1001],
          [budget_ms: 1.0],
          %{}
        ] do
      assert {:error, :invalid_request} = Request.local("health", %{}, opts, identity)
    end

    for op <- ["hello" | Request.operations()] do
      req = fixture("requests/" <> op)

      assert {:error, :invalid_request} =
               Request.validate(put_in(req, ["params", "caller"], "in_vm"), identity)
    end
  end

  test "strict parameter ranges, enums and full component and process handles", %{
    identity: identity
  } do
    for {op, params} <- [
          {"supervision", %{"depth" => 3}},
          {"supervision", %{"root" => "runtime"}},
          {"supervision", %{"limit" => 0}},
          {"processes", %{"limit" => 101}},
          {"processes", %{"sort" => "cpu"}},
          {"processes", %{limit: 10}},
          {"process", %{}},
          {"component", %{"id" => String.duplicate("a", 100_000)}},
          {"process", %{"id" => self()}},
          {"overview", %{profile: "production"}},
          {"components", []}
        ] do
      assert {:error, :invalid_request} = Request.local(op, params, [], identity)
    end

    for depth <- 0..2, root <- ~w(core web all), limit <- [1, 100] do
      assert {:ok, _} =
               Request.local(
                 "supervision",
                 %{"depth" => depth, "root" => root, "limit" => limit},
                 [],
                 identity
               )
    end

    for id <- [
          "a",
          "a.b.c",
          "9name.key",
          "core.Cache",
          "core.key\n",
          "a." <> String.duplicate("b", 32)
        ] do
      refute Fields.id?(:component, id)
    end

    assert Fields.id?(:component, String.duplicate("a", 31) <> "." <> String.duplicate("b", 31))
    assert Fields.id?(:process, "pr_" <> String.duplicate("0", 32))
    refute Fields.id?(:process, "pr_" <> String.duplicate("A", 32))
  end

  test "only the remaining relative budget crosses the wire", %{identity: identity} do
    for ms <- [1, 1000] do
      assert {:ok, req} = Request.local("health", %{}, [budget_ms: ms], identity)
      assert Request.deadline(req, -5000, 5000) == -5000 + ms
      assert Request.deadline(req, -5000, 15) == -5000 + min(ms, 15)
      assert Request.deadline(req, -5000, -1) == -5000
      assert {:ok, _} = Frame.encode(:request, req)
    end
  end
end
