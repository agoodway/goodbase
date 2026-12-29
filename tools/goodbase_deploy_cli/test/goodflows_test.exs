defmodule GoodBase.Deploy.GoodFlowsTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO
  alias GoodBase.Deploy.GoodFlows

  @origin "http://gf.test"
  @prefix "/api/v1/projects/acme"
  @key "sk_test_SECRETKEY"
  @id String.duplicate("ab", 32)
  @other String.duplicate("cd", 32)
  @rev String.duplicate("1a2b3c4d5e", 4)
  @release %{
    environment: "production",
    deployment_id: @id,
    generation: 10,
    revision: @rev,
    digest: "sha256:00",
    build_id: "b1"
  }
  @row %{"id" => "dep_1", "status" => "in_progress"}
  @defaults %{
    {:post, "/releases"} => [{201, %{"status" => "draft"}}],
    {:post, "/releases/#{@rev}/publish"} => [{200, %{"status" => "published"}}],
    {:get, "/deployments"} => [{200, []}],
    {:post, "/deployments"} => [{201, @row}],
    {:post, "/deployments/dep_1/status"} => [{200, %{@row | "status" => "succeeded"}}]
  }

  # Plays scripted replies per {method, path}, repeating the last one, and
  # records each request as a message to the test process.
  defp fake(script) do
    test = self()
    Process.put(:script, Map.merge(@defaults, script))

    fn method, url, headers, body, timeout ->
      "#{@origin}#{@prefix}" <> path = url
      key = {method, URI.parse(path).path}
      send(test, {:request, method, path, Map.new(headers), body, timeout})
      script = Process.get(:script)

      {reply, rest} =
        case Map.get(script, key, [{404, nil}]) do
          [reply] -> {reply, [reply]}
          [reply | rest] -> {reply, rest}
        end

      Process.put(:script, Map.put(script, key, rest))
      encode(reply)
    end
  end

  defp encode({status, data}) when is_integer(status),
    do: {:ok, status, [], JSON.encode!(%{"data" => data})}

  defp encode(raw), do: raw

  defp config(script, extra \\ %{}) do
    Process.put(:clock, 0)

    Map.merge(
      %{
        url: @origin,
        project: "acme",
        key: @key,
        deployment_url: nil,
        request: fake(script),
        sleep: fn ms -> Process.put(:clock, Process.get(:clock) + ms) end,
        now: fn -> Process.get(:clock) end
      },
      extra
    )
  end

  defp run(config, event) do
    err = capture_io(:stderr, fn -> assert GoodFlows.reporter(config).(event) == :ok end)
    {err, calls()}
  end

  defp calls do
    receive do
      {:request, method, path, headers, body, timeout} ->
        [{method, path, headers, body, timeout} | calls()]
    after
      0 -> []
    end
  end

  defp pinned(release \\ @release), do: %{event: :pinned, release: release}
  defp finished(result), do: %{event: :finished, release: @release, result: result}
  defp paths(calls), do: Enum.map(calls, fn {m, p, _, _, _} -> {m, p} end)
  defp decode({_, _, _, body, _}), do: JSON.decode!(body)

  test "pinned creates and publishes the release, sweeps, then starts the deployment" do
    config = config(%{}, %{deployment_url: "https://demo.example"})
    {err, calls} = run(config, pinned())

    query = "environment=production&status=in_progress&limit=200"

    assert paths(calls) == [
             {:post, "/releases"},
             {:post, "/releases/#{@rev}/publish"},
             {:get, "/deployments?" <> query},
             {:post, "/deployments"}
           ]

    for {_, _, headers, _, timeout} <- calls do
      assert headers["authorization"] == "Bearer #{@key}"
      assert headers["accept"] == "application/json"
      assert timeout <= 10_000
    end

    [create, publish, sweep, start] = calls
    assert decode(create) == %{"version" => @rev, "commit" => @rev}
    assert elem(create, 2)["content-type"] == "application/json"
    assert elem(publish, 3) == nil and elem(sweep, 3) == nil

    assert decode(start) == %{
             "version" => @rev,
             "environment" => "production",
             "external_id" => "#{@id}:10",
             "url" => "https://demo.example"
           }

    assert err == "GoodFlows: production deployment of 1a2b3c4 recorded (in_progress).\n"
  end

  test "a 503 on start is retried once with the identical body" do
    script = %{{:post, "/deployments"} => [{503, nil}, {201, @row}]}
    {err, calls} = run(config(script), pinned())

    starts = for {:post, "/deployments", _, body, _} <- calls, do: body
    assert [body, body] = starts
    assert List.last(paths(calls)) == {:post, "/deployments"}
    assert Process.get(:clock) == 500
    assert err =~ "recorded (in_progress)"
  end

  test "a 409 on start is sent once and warns" do
    script = %{{:post, "/deployments"} => [{409, %{"code" => "external_id_conflict"}}]}
    {err, calls} = run(config(script), pinned())

    assert Enum.count(paths(calls), &(&1 == {:post, "/deployments"})) == 1

    assert err ==
             "GoodFlows: deployment start conflicts with an existing GoodFlows record; deployment not recorded.\n"
  end

  test "a published release is not published again" do
    script = %{{:post, "/releases"} => [{200, %{"status" => "published"}}]}
    {_, calls} = run(config(script), pinned())

    assert [{:post, "/releases"}, {:get, _}, {:post, "/deployments"}] = paths(calls)
  end

  test "a release conflict stops before any other call" do
    script = %{{:post, "/releases"} => [{409, nil}]}
    {err, calls} = run(config(script), pinned())

    assert paths(calls) == [{:post, "/releases"}]
    assert err =~ "release conflicts"
  end

  test "finish skips the status call when GoodFlows already has the final status" do
    script = %{{:post, "/deployments"} => [{200, %{@row | "status" => "succeeded"}}]}
    {err, calls} = run(config(script), finished(:ok))

    assert paths(calls) == [{:post, "/deployments"}]
    assert decode(hd(calls))["external_id"] == "#{@id}:10"
    assert err == "GoodFlows: production deployment of 1a2b3c4 already succeeded.\n"
  end

  for {result, final} <- [ok: "succeeded", setup: "succeeded", superseded: "failed"] do
    test "finish #{result} sets an in-progress deployment #{final}" do
      script = %{{:post, "/deployments"} => [{200, @row}]}
      {err, calls} = run(config(script), finished(unquote(result)))
      {_, pinned_calls} = run(config(script), pinned())
      start = List.last(pinned_calls)

      assert paths(calls) == [{:post, "/deployments"}, {:post, "/deployments/dep_1/status"}]
      assert elem(hd(calls), 3) == elem(start, 3)
      assert decode(List.last(calls)) == %{"status" => unquote(final)}
      assert err == "GoodFlows: production deployment of 1a2b3c4 #{unquote(final)}.\n"
    end
  end

  test "finish after a stopped run makes no call" do
    {err, calls} = run(config(%{}), finished(:busy))

    assert calls == []
    assert err == "GoodFlows: deployment stays in progress; resume #{@id} to finish it.\n"
  end

  test "the sweep fails only older Goodbase generations" do
    rows = [
      %{"id" => "g9", "external_id" => "#{@other}:9"},
      %{"id" => "g10", "external_id" => "#{@other}:10"},
      %{"id" => "g11", "external_id" => "#{@other}:11"},
      %{"id" => "upper", "external_id" => "#{String.upcase(@other)}:1"},
      %{"id" => "none", "external_id" => nil},
      %{"id" => "gh", "external_id" => "gh-123"}
    ]

    {_, calls} = run(config(%{{:get, "/deployments"} => [{200, rows}]}), pinned())

    failed =
      for {:post, "/deployments/" <> _ = p, _, _, _} = c <- calls, p != "/deployments", do: c

    assert [{_, "/deployments/g9/status", _, _, _} = call] = failed
    assert decode(call) == %{"status" => "failed"}
    assert List.last(paths(calls)) == {:post, "/deployments"}
  end

  test "a failed sweep still starts the deployment" do
    {err, calls} = run(config(%{{:get, "/deployments"} => [{400, nil}]}), pinned())

    assert List.last(paths(calls)) == {:post, "/deployments"}
    assert err =~ "recorded (in_progress)"
  end

  test "an invalid revision or environment warns once and makes no call" do
    for release <- [
          %{@release | revision: "abc"},
          %{@release | environment: String.duplicate("e", 65)}
        ] do
      {err, calls} = run(config(%{}), pinned(release))

      assert calls == []
      assert [_] = String.split(err, "\n", trim: true)
      assert err =~ "deployment not recorded"
    end
  end

  test "warnings never show the key or response bodies" do
    marker = %{"detail" => "MARKER-#{@key}-BODY"}

    {err500, _} = run(config(%{{:post, "/releases"} => [{500, marker}]}), pinned())
    {err401, _} = run(config(%{{:post, "/releases"} => [{401, marker}]}), pinned())
    {err403, _} = run(config(%{{:post, "/deployments"} => [{403, marker}]}), finished(:ok))

    assert err500 =~ "HTTP 500"
    assert err401 == "GoodFlows key rejected; deployment not recorded.\n"
    assert err403 == err401

    for err <- [err500, err401, err403] do
      refute err =~ @key
      refute err =~ "MARKER"
    end
  end

  test "retries stop within the 30 second budget" do
    slow = fn _, _, _, _, timeout ->
      Process.put(:attempts, Process.get(:attempts, 0) + 1)
      Process.put(:clock, Process.get(:clock) + timeout)
      {:ok, 503, [], ""}
    end

    {err, _} = run(config(%{}, %{request: slow}), pinned())
    assert Process.get(:clock) <= 30_000
    assert Process.get(:attempts) == 3
    assert err =~ "release failed (HTTP 503)"
  end

  test "retry-after sets the delay" do
    script = %{{:post, "/releases"} => [{:ok, 429, [{"retry-after", "3"}], ""}, {201, %{}}]}
    {_, calls} = run(config(script), pinned())

    assert Process.get(:clock) == 3000
    assert Enum.count(paths(calls), &(&1 == {:post, "/releases"})) == 2
  end

  test "the default request talks HTTP to a real listener" do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen)
    test = self()

    replies = [
      {201, %{"status" => "draft"}},
      {200, %{"status" => "published"}},
      {200, []},
      {201, @row}
    ]

    spawn_link(fn -> serve(listen, test, replies) end)

    config = %{url: "http://127.0.0.1:#{port}", project: "acme", key: @key, deployment_url: nil}
    err = capture_io(:stderr, fn -> GoodFlows.reporter(config).(pinned()) end)

    assert_receive {:http, "POST", "#{@prefix}/releases", _, _}, 5000
    assert_receive {:http, "POST", "#{@prefix}/releases/#{@rev}/publish", _, ""}, 5000
    assert_receive {:http, "GET", "#{@prefix}/deployments?" <> _, _, ""}, 5000
    assert_receive {:http, "POST", "#{@prefix}/deployments", headers, body}, 5000
    assert headers["authorization"] == "Bearer #{@key}"
    assert headers["content-type"] == "application/json"

    assert JSON.decode!(body) == %{
             "version" => @rev,
             "environment" => "production",
             "external_id" => "#{@id}:10"
           }

    assert err == "GoodFlows: production deployment of 1a2b3c4 recorded (in_progress).\n"
  end

  defp serve(listen, test, replies) do
    for {status, data} <- replies do
      {:ok, socket} = :gen_tcp.accept(listen, 5000)
      {head, body} = read(socket, "")
      [line | headers] = String.split(head, "\r\n")
      [method, path, "HTTP/1.1"] = String.split(line, " ")

      headers =
        Map.new(headers, fn h ->
          [k, v] = String.split(h, ":", parts: 2)
          {String.downcase(k), String.trim(v)}
        end)

      send(test, {:http, method, path, headers, body})

      payload = JSON.encode!(%{"data" => data})

      :ok =
        :gen_tcp.send(socket, [
          "HTTP/1.1 #{status} OK\r\ncontent-type: application/json\r\n",
          "connection: close\r\ncontent-length: #{byte_size(payload)}\r\n\r\n",
          payload
        ])

      :gen_tcp.close(socket)
    end
  end

  defp read(socket, acc) do
    with [head, body] <- String.split(acc, "\r\n\r\n", parts: 2),
         [_, length] <- Regex.run(~r/content-length:\s*(\d+)/i, head) || [nil, "0"],
         true <- byte_size(body) >= String.to_integer(length) do
      {head, body}
    else
      _ ->
        {:ok, data} = :gen_tcp.recv(socket, 0, 5000)
        read(socket, acc <> data)
    end
  end
end
