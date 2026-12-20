defmodule GoodBase.Runtime.Verification.ArtifactsTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Verification.Artifacts
  alias GoodBase.Runtime.Verification.Artifacts.Helper
  alias GoodBase.Runtime.Verification.Evaluator
  alias Mix.Tasks.Goodbase.Runtime.Verify

  @fixtures Path.expand("../../../fixtures/facts", __DIR__)
  @frozen_at "2026-12-13T15:00:03.000000Z"
  @evaluated_at "2026-12-13T15:00:04.000000Z"
  @assert %{
    "mode" => "assert",
    "run" => File.read!(Path.join(@fixtures, "save.run.json")),
    "policy" => File.read!(Path.join(@fixtures, "save.policy.json"))
  }

  defp text(name), do: File.read!(Path.join(@fixtures, name <> ".json"))
  defp fixture(name), do: Jason.decode!(text(name))

  defdelegate validate_run(run), to: Evaluator

  def evaluate(:assert, nil, _candidate, policy, _now) do
    case policy do
      %{"test" => "crash"} ->
        raise "private canary"

      %{"test" => "oversize"} ->
        {:ok, Map.put(fixture("save.report"), "padding", String.duplicate("x", 65_536))}

      %{"test" => "refs"} ->
        {:ok,
         put_in(fixture("save.report"), ["checks", Access.at(0), "refs"], [
           String.duplicate("x", 65_536)
         ])}

      %{"test" => "unknown"} ->
        {:ok, Map.merge(fixture("save.report"), %{"status" => "inconclusive", "exit_code" => 3})}
    end
  end

  defp trial do
    Map.merge(fixture("save.facts"), Map.take(fixture("save.run"), ~w(environment build_id)))
  end

  defp freeze(manifest, trials) do
    %{
      "mode" => "freeze",
      "manifest" => Jason.encode!(manifest),
      "trials" => Enum.map(trials, fn item -> item && Jason.encode!(item) end)
    }
  end

  defp reply(request, evaluator \\ Evaluator) do
    raw = if is_map(request), do: Jason.encode!(request), else: request
    now = if match?(%{"mode" => "freeze"}, request), do: @frozen_at, else: @evaluated_at
    line = Helper.reply(raw, evaluator, now)
    assert [json, ""] = String.split(line, "\n")
    refute String.contains?(line, "canary")
    Jason.decode!(json)
  end

  defp invalid(request, code) do
    assert %{
             "ok" => false,
             "status" => "invalid",
             "exit_code" => 2,
             "error" => %{"code" => ^code, "field" => nil, "retryable" => false}
           } = reply(request)
  end

  test "assert and compare pass exact ordered inputs and return evaluator reports" do
    assert reply(@assert) == %{"ok" => true, "data" => fixture("save.report")}

    request = %{
      "mode" => "compare",
      "baseline" => text("save.run"),
      "candidate" => text("candidate.run"),
      "policy" => text("compare.policy")
    }

    assert reply(request) == %{"ok" => true, "data" => fixture("compare.report")}
  end

  test "failure and inconclusive verdicts complete normally, errors stay typed and private" do
    assert reply(%{@assert | "run" => text("failed_with_loss.run")}) ==
             %{"ok" => true, "data" => fixture("failed_with_loss.report")}

    assert %{"ok" => true, "data" => %{"exit_code" => 3}} =
             reply(%{@assert | "policy" => ~s({"test":"unknown"})}, __MODULE__)

    assert %{"exit_code" => 2, "error" => %{"code" => "invalid_policy"}} =
             reply(%{@assert | "policy" => "{}"})

    assert %{"exit_code" => 4, "error" => %{"code" => "evaluator_unavailable"}} =
             reply(@assert, Missing)

    assert %{"exit_code" => 4, "error" => %{"code" => "internal_error"}} =
             reply(%{@assert | "policy" => ~s({"test":"crash"})}, __MODULE__)
  end

  test "oversized reports drop optional references with counts or return a complete error" do
    %{"data" => %{"checks" => [first | _]}} =
      reply(%{@assert | "policy" => ~s({"test":"refs"})}, __MODULE__)

    assert first["refs"] == []
    assert first["omitted_refs"] == hd(fixture("save.report")["checks"])["omitted_refs"] + 1

    assert %{"exit_code" => 4, "error" => %{"code" => "output_limit"}} =
             reply(%{@assert | "policy" => ~s({"test":"oversize"})}, __MODULE__)
  end

  test "closed requests reject malformed JSON, trailing data, aliases and repeated decoded keys" do
    for raw <- [
          "",
          <<255>>,
          "{}",
          "[1]",
          "{}{}",
          ~s({"mode":"assert","mode":"compare"}),
          String.duplicate(" ", 2_097_153),
          Map.put(@assert, "path", "canary")
        ] do
      invalid(raw, "invalid_request")
    end

    for raw <- [
          ~S({"a":[{"id":1,"\u0069d":2}]}),
          ~s({"a":1.0}),
          ~s({"a":2e1}),
          ~s({"a":9007199254740992}),
          ~s({"a":-9007199254740992}),
          %{}
        ] do
      invalid(%{@assert | "policy" => raw}, "invalid_policy")
    end

    invalid(%{@assert | "run" => ~s({"id":1,"id":2})}, "invalid_run")

    invalid(
      %{@assert | "run" => String.replace(text("save.run"), "build_a", "canary")},
      "invalid_run"
    )
  end

  test "depth and byte limits include the root and all whitespace" do
    nested = fn n -> ~s({"x":) <> String.duplicate("[", n) <> String.duplicate("]", n) <> "}" end
    assert {:ok, _} = Artifacts.decode_policy(nested.(11))
    assert {:error, :invalid_policy} = Artifacts.decode_policy(nested.(12))

    for {name, limit, decode, code} <- [
          {"save.policy", 16_384, &Artifacts.decode_policy/1, :invalid_policy},
          {"save.manifest", 16_384, &Artifacts.decode_manifest/1, :invalid_manifest},
          {"save.run", 262_144, &Artifacts.decode_run(&1, Evaluator), :invalid_run}
        ] do
      bytes = String.pad_trailing(text(name), limit)
      assert {:ok, _} = decode.(bytes)
      assert {:error, ^code} = decode.(bytes <> " ")
    end
  end

  test "freeze matches the complete run and the failed oracle with a shared loss exactly" do
    manifest = fixture("save.manifest")
    assert reply(freeze(manifest, [trial()])) == %{"ok" => true, "data" => fixture("save.run")}

    expected = fixture("failed_with_loss.run")
    [sample] = expected["samples"]
    [gap] = sample["gaps"]

    partial =
      Enum.reduce(gap["affects"], trial(), fn name, acc ->
        update_in(acc, ["metrics", name], fn fact ->
          Map.merge(fact, %{
            "samples" => 0,
            "population" => nil,
            "value" => nil,
            "refs" => [],
            "omitted_refs" => 0,
            "gaps" => [Map.take(gap, ~w(code lost))]
          })
        end)
      end)

    failed = put_in(manifest, ["samples", Access.at(0), "outcome"], "failed")

    assert reply(freeze(failed, [%{partial | "revision" => sample["revision"]}])) == %{
             "ok" => true,
             "data" => expected
           }
  end

  test "manifest validation rejects unsafe or inconsistent driver plans" do
    manifest = fixture("save.manifest")
    [sample] = manifest["samples"]

    for bad <- [
          Map.put(manifest, "extra", 0),
          %{manifest | "schema" => "v2"},
          %{manifest | "samples" => []},
          %{manifest | "samples" => [%{sample | "outcome" => "pass"}]},
          %{manifest | "samples" => [%{sample | "observation_id" => nil}]},
          put_in(%{manifest | "samples" => [sample, sample]}, ["workload", "trials"], 2),
          put_in(manifest, ["workload", "version"], 0),
          put_in(manifest, ["workload", "warmups"], 11),
          put_in(manifest, ["workload", "concurrency"], 2),
          put_in(manifest, ["workload", "id"], "canary!"),
          put_in(manifest, ["workload", "root", "event"], String.duplicate("a", 65))
        ] do
      invalid(freeze(bad, []), "invalid_manifest")
    end
  end

  test "a missing trial keeps its slot and unknown oracle results remain gaps" do
    manifest = fixture("save.manifest")
    unknown = %{hd(manifest["samples"]) | "outcome" => "unknown"}
    missing = %{unknown | "observation_id" => nil}
    plan = put_in(%{manifest | "samples" => [missing, unknown]}, ["workload", "trials"], 2)
    assert %{"data" => %{"samples" => [first, second]}} = reply(freeze(plan, [nil, trial()]))
    assert [%{"code" => "missing_trial", "trial" => 1}] = first["gaps"]
    assert Enum.all?(first["metrics"], fn {_, metric} -> is_nil(metric["value"]) end)
    assert [%{"code" => "unknown_oracle", "trial" => 2}] = second["gaps"]
    invalid(freeze(plan, [trial(), nil]), "invalid_trial")
  end

  test "trial shape, authorization projection, ordering, scan and identity must agree" do
    manifest = fixture("save.manifest")

    for bad <- [
          nil,
          Map.put(trial(), "sql", "canary"),
          Map.put(trial(), "examined", 10_001),
          %{trial() | "epoch" => "wrong"},
          %{trial() | "repos" => []},
          put_in(trial(), ["metrics", "db.queries", "samples"], 0)
        ] do
      invalid(freeze(manifest, [bad]), "invalid_trial")
    end

    request = freeze(manifest, [trial()])
    duplicate = String.replace(request["manifest"], ~s("version":1), ~s("version":1,"version":1))
    invalid(%{request | "manifest" => duplicate}, "invalid_manifest")
    invalid(%{request | "trials" => [~s({"x":1,"x":1})]}, "invalid_trial")

    invalid(
      %{request | "trials" => [String.pad_trailing(hd(request["trials"]), 65_537)]},
      "invalid_trial"
    )

    {plan, [a, b]} = series(2)
    invalid(freeze(plan, [b, a]), "invalid_trial")
    invalid(freeze(plan, [a, %{b | "runtime_id" => "other"}]), "invalid_trial")
    invalid(freeze(plan, [a, %{b | "build_id" => "other"}]), "invalid_trial")
    invalid(freeze(plan, [a, put_in(b, ["environment", "otp"], "27")]), "invalid_trial")
    invalid(freeze(plan, [a]), "invalid_trial")
    {plan, trials} = series(6)
    invalid(freeze(plan, Enum.map(trials, &Map.put(&1, "examined", 10_000))), "invalid_trial")
  end

  test "large freezes cross the display limit but never publish an oversized run" do
    {plan, trials} = series(10)

    codes =
      ~w(dropped sampled evicted truncated capture_disabled scan_limit unknown_coverage
               untracked_child ambiguous_attribution missing_start missing_stop stale_revision redacted_selector unpinned_revision)

    metrics =
      trial()["metrics"]
      |> Enum.with_index(1)
      |> Map.new(fn {{name, fact}, lost} ->
        losses = Enum.map(codes, &%{"code" => &1, "lost" => lost})

        {name,
         %{
           fact
           | "value" => nil,
             "samples" => 0,
             "population" => nil,
             "gaps" => losses,
             "refs" => [],
             "omitted_refs" => 0
         }}
      end)

    partial =
      Enum.map(trials, &%{&1 | "metrics" => metrics, "root_id" => nil, "root_event_id" => nil})

    request = freeze(plan, partial)

    assert %{"ok" => true, "data" => run} =
             reply(%{request | "manifest" => String.pad_trailing(request["manifest"], 4_097)})

    assert byte_size(Jason.encode!(run)) in 65_537..262_144
    assert length(run["samples"]) == 10

    overflowing =
      Enum.map(
        partial,
        &put_in(
          &1,
          ["metrics", "db.queries", "gaps"],
          Enum.map(1..400, fn n -> %{"code" => "dropped", "lost" => n} end)
        )
      )

    assert %{"ok" => false, "error" => %{"code" => "output_limit"}} =
             reply(freeze(plan, overflowing))
  end

  test "Mix entry reads one byte stream and rejects arguments without exposing input" do
    for {args, input} <- [{[], ~s({"mode":"☃"})}, {["canary"], ""}, {[], ""}] do
      output =
        ExUnit.CaptureIO.capture_io([input: input, capture_prompt: false], fn ->
          Verify.run(args)
        end)

      assert %{"error" => %{"code" => "invalid_request"}} = Jason.decode!(output)
      assert length(String.split(output, "\n")) == 2
      refute output =~ "canary"
    end
  end

  defp series(n) do
    trials =
      for i <- 1..n do
        suffix = i |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(32, "0")

        %{
          trial()
          | "observation_id" => binary_part(trial()["observation_id"], 0, 37) <> suffix,
            "revision" => "rev_" <> suffix
        }
      end

    samples = Enum.map(trials, &%{"observation_id" => &1["observation_id"], "outcome" => "ok"})
    plan = put_in(%{fixture("save.manifest") | "samples" => samples}, ["workload", "trials"], n)
    {plan, trials}
  end

  @tag :tmp_dir
  test "file publication is exclusive, owner-only and round trips the validated bytes", %{
    tmp_dir: dir
  } do
    on_exit(fn -> File.rm_rf!(dir) end)
    path = Path.join(dir, "run")
    link = Path.join(dir, "link")
    run = fixture("save.run")
    assert :ok = Artifacts.write_run(run, path, Evaluator)
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
    assert {:ok, ^run} = Artifacts.read_run(path, Evaluator)

    assert {:error, :write_failed} =
             Artifacts.write_run(fixture("candidate.run"), path, Evaluator)

    File.ln_s!("absent", link)
    assert {:error, :write_failed} = Artifacts.write_run(run, link, Evaluator)
    assert Enum.sort(File.ls!(dir)) == ["link", "run"]
    assert {:ok, ^run} = Artifacts.read_run(path, Evaluator)
    assert {:error, :read_failed} = Artifacts.read_run(link, Evaluator)
    File.write!(path, String.replace(text("save.run"), "build_a", "tampered"))
    assert {:error, :invalid_run} = Artifacts.read_run(path, Evaluator)
    File.write!(path, String.pad_trailing(text("save.run"), 262_145))
    assert {:error, :invalid_run} = Artifacts.read_run(path, Evaluator)
    assert {:error, :invalid_run} = Artifacts.write_run(%{}, path, Evaluator)
    assert {:error, :invalid_run} = Artifacts.write_run(%{"private" => self()}, path, Evaluator)
  end
end
