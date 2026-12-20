defmodule GoodBase.Runtime.Local.ListenerTest do
  use ExUnit.Case, async: true

  import Bitwise, only: [band: 2]
  import ExUnit.CaptureLog

  alias GoodBase.Runtime.Contract.Envelope
  alias GoodBase.Runtime.Contract.Frame
  alias GoodBase.Runtime.Local.Listener

  @moduletag skip: :os.type() != {:unix, :linux}
  @started_at "2026-12-13T15:00:00.000Z"
  @hello Path.expand("../../../fixtures/wire/requests/hello.json", __DIR__)

  setup_all do
    {user, 0} = System.cmd("id", ["-u"])
    %{uid: user |> String.trim() |> String.to_integer()}
  end

  setup %{uid: uid} do
    digest = hex(32)
    instance = hex(16)
    base = "/tmp/gbr-#{uid}"
    dir = Path.join(base, binary_part(digest, 0, 24))
    path = Path.join(dir, instance <> ".sock")

    identity = %{
      worktree_id: "wt_" <> digest,
      runtime_id: "ri_" <> instance,
      started_at: @started_at,
      environment: "dev",
      build_id: nil,
      started_mono_ms: System.monotonic_time(:millisecond)
    }

    request =
      @hello
      |> File.read!()
      |> Jason.decode!()
      |> Map.merge(%{"runtime_id" => identity.runtime_id, "worktree_id" => identity.worktree_id})

    on_exit(fn -> File.rmdir(dir) end)
    %{uid: uid, base: base, dir: dir, path: path, identity: identity, request: request}
  end

  test "binds the private Linux endpoint, forwards the original hello once and unlinks on stop",
       ctx do
    parent = self()

    listen(ctx, fn request ->
      send(parent, {:dispatch, request})
      hello(request, ctx.identity)
    end)

    for directory <- [ctx.base, ctx.dir] do
      stat = File.lstat!(directory)
      assert stat.uid == ctx.uid
      assert band(stat.mode, 0o177777) == 0o40700
    end

    socket = File.lstat!(ctx.path)
    assert socket.uid == ctx.uid
    assert band(socket.mode, 0o177777) == 0o140600

    client = connect(ctx)
    <<prefix::binary-size(2), rest::binary>> = encode(ctx.request)
    :ok = :socket.send(client, prefix)
    :ok = :socket.send(client, rest)

    assert_receive {:dispatch, request}, 500
    assert request == ctx.request
    assert {:ok, response} = hello(request, ctx.identity)
    assert reply(client) == response
    assert_closed(client)
    refute_received {:dispatch, _}
    stop_supervised!(Listener)
    assert {:error, :enoent} = File.lstat(ctx.path)
  end

  test "rejects invalid identity, disabled and failed identity lookup without exposing details",
       ctx do
    invalid = %{ctx.identity | runtime_id: "ri_" <> String.duplicate("../", 11)}

    for callback <- [
          fn -> {:ok, invalid} end,
          fn -> {:error, :disabled} end,
          fn -> raise "private_detail" end
        ] do
      assert {:error, :unsafe_endpoint} =
               Listener.start_link(identity: callback, dispatch_local: &unused/1)
    end

    refute File.exists?(ctx.dir)
  end

  test "refuses a link or broad permissions on the worktree directory", ctx do
    listen(ctx)
    stop_supervised!(Listener)
    File.chmod!(ctx.dir, 0o750)
    assert_unsafe(ctx)
    assert band(File.lstat!(ctx.dir).mode, 0o777) == 0o750
    File.rmdir!(ctx.dir)
    File.ln_s!(ctx.base, ctx.dir)
    on_exit(fn -> File.rm(ctx.dir) end)
    assert_unsafe(ctx)
    assert File.read_link!(ctx.dir) == ctx.base
  end

  test "startup removes abandoned sockets but leaves another generation mid-bind alone", ctx do
    listen(ctx)
    stop_supervised!(Listener)

    stale =
      for _ <- 1..33 do
        path = Path.join(ctx.dir, hex(16) <> ".sock")
        {:ok, socket} = :socket.open(:local, :stream)
        :ok = :socket.bind(socket, %{family: :local, path: path})
        :ok = :socket.close(socket)
        path
      end

    starting = Path.join(ctx.dir, hex(16) <> ".sock")
    on_exit(fn -> Enum.each([starting | stale], &File.rm/1) end)
    {:ok, socket} = :socket.open(:local, :stream)
    :ok = :socket.bind(socket, %{family: :local, path: starting})

    listen(ctx)
    assert File.exists?(starting)
    :ok = :socket.close(socket)
    refute Enum.any?(stale, &File.exists?/1)
  end

  test "never replaces a live listener, existing file or link", ctx do
    listen(ctx)
    assert_unsafe(ctx)
    assert exchange(ctx, ctx.request)["ok"]
    stop_supervised!(Listener)
    on_exit(fn -> File.rm(ctx.path) end)
    File.write!(ctx.path, "untouched")
    assert_unsafe(ctx)
    assert File.read!(ctx.path) == "untouched"
    File.rm!(ctx.path)
    File.ln_s!(ctx.base, ctx.path)
    assert_unsafe(ctx)
    assert File.read_link!(ctx.path) == ctx.base
  end

  test "leaves a replacement socket with a different inode on shutdown", ctx do
    listen(ctx)
    File.rm!(ctx.path)
    {:ok, replacement} = :socket.open(:local, :stream)
    :ok = :socket.bind(replacement, address(ctx))
    on_exit(fn -> File.rm(ctx.path) end)
    inode = File.lstat!(ctx.path).inode
    stop_supervised!(Listener)
    assert File.lstat!(ctx.path).inode == inode
    :socket.close(replacement)
  end

  test "checks even the undisclosed digest suffix and the complete runtime before dispatch",
       ctx do
    parent = self()
    listen(ctx, fn request -> send(parent, {:unexpected, request}) end)
    <<"wt_", prefix::binary-size(24), _::binary>> = ctx.identity.worktree_id
    tree = "wt_" <> prefix <> hex(20)
    mismatch = exchange(ctx, %{ctx.request | "worktree_id" => tree})
    assert mismatch["error"]["code"] == "identity_mismatch"
    assert is_nil(mismatch["worktree_id"])
    assert is_nil(mismatch["runtime_id"])
    stale = exchange(ctx, %{ctx.request | "runtime_id" => "ri_" <> hex(16)})
    assert stale["error"]["code"] == "stale_instance"
    assert is_nil(stale["runtime_id"])
    refute_received {:unexpected, _}
  end

  test "delegates operation validation and relays typed errors", ctx do
    parent = self()

    listen(ctx, fn request ->
      send(parent, {:dispatch, request})
      hello(request, ctx.identity)
    end)

    for {request, code} <- [
          {%{ctx.request | "version" => 2}, "unsupported_version"},
          {Map.put(ctx.request, "policy", "production"), "invalid_request"},
          {%{ctx.request | "operation" => "unrecognized"}, "invalid_request"}
        ] do
      assert exchange(ctx, request)["error"]["code"] == code
      assert_received {:dispatch, ^request}
    end
  end

  test "closes unsafe frames and pipelining without dispatch", ctx do
    parent = self()
    listen(ctx, fn request -> send(parent, {:unexpected, request}) end)
    json = Jason.encode!(ctx.request)

    for bytes <- [
          <<0::32>>,
          <<4097::32>>,
          <<0xFFFFFFFF::32>>,
          frame(<<255>>),
          frame(json <> "{}"),
          frame(~s({"operation":"hello",) <> binary_part(json, 1, byte_size(json) - 1)),
          frame(~s({"a":[[[[[[[[]]]]]]]]})),
          frame(json) <> frame(json)
        ] do
      client = connect(ctx)
      :ok = :socket.send(client, bytes)
      assert_closed(client)
    end

    refute_received {:unexpected, _}
  end

  test "accepts the exact request ceiling including whitespace", ctx do
    listen(ctx)
    client = connect(ctx)
    body = Jason.encode!(ctx.request)
    :ok = :socket.send(client, frame(String.pad_trailing(body, 4096)))
    assert reply(client)["ok"]
  end

  test "shares a single 250 ms receive budget between header and body", ctx do
    listen(ctx)
    client = connect(ctx)
    :ok = :socket.send(client, <<0, 0>>)
    Process.sleep(150)
    :ok = :socket.send(client, <<0, 100>>)
    assert_closed(client, 200)
    assert exchange(ctx, ctx.request)["ok"]
  end

  test "four occupied slots allow immediate busy only, cancellation releases them", ctx do
    listener = listen_blocking(ctx)
    blocked = for _ <- 1..4, do: block(ctx)
    :sys.suspend(listener)
    full = send_request(ctx, ctx.request)
    partial = connect(ctx)
    :ok = :socket.send(partial, <<0>>)
    :sys.resume(listener)
    assert reply(full)["error"]["code"] == "busy"
    assert_closed(partial)
    refute_received {:working, _}

    for {client, monitor} <- blocked do
      :socket.close(client)
      assert_receive {:DOWN, ^monitor, :process, _, :killed}, 400
    end

    assert exchange(ctx, ctx.request)["ok"]
  end

  test "deadline kills unresponsive dispatch and the listener stays available", ctx do
    listen_blocking(ctx)
    {client, monitor} = block(ctx, 100)
    assert reply(client)["error"]["code"] == "timeout"
    assert_receive {:DOWN, ^monitor, :process, _, :killed}, 300
    assert exchange(ctx, ctx.request)["ok"]
  end

  test "shutdown interrupts dispatch and closes accepted sockets", ctx do
    listen_blocking(ctx)
    {client, monitor} = block(ctx)
    stop_supervised!(Listener)
    assert_receive {:DOWN, ^monitor, :process, _, :killed}, 300
    assert_closed(client)
    refute File.exists?(ctx.path)
  end

  test "suppresses callback exceptions, stale successes and oversized responses", ctx do
    {:ok, valid} = hello(ctx.request, ctx.identity)

    listen(ctx, fn
      %{"operation" => "health"} -> raise "private_detail"
      %{"operation" => "overview"} -> {:ok, %{valid | "runtime_id" => "ri_" <> hex(16)}}
      _ -> {:ok, %{valid | "data" => String.duplicate("x", 65_536)}}
    end)

    log =
      capture_log(fn ->
        for {op, code} <- [
              {"health", "internal"},
              {"overview", "invalid_projection"},
              {"hello", "response_too_large"}
            ] do
          response = exchange(ctx, %{ctx.request | "operation" => op})
          assert response["error"]["code"] == code
          assert is_nil(response["data"])
        end
      end)

    refute log =~ "private_detail"
  end

  defp listen_blocking(ctx) do
    parent = self()

    listen(ctx, fn
      %{"operation" => "overview"} ->
        send(parent, {:working, self()})
        Process.sleep(:infinity)

      request ->
        hello(request, ctx.identity)
    end)
  end

  defp block(ctx, budget \\ 1000) do
    client = send_request(ctx, %{ctx.request | "operation" => "overview", "budget_ms" => budget})
    assert_receive {:working, pid}, 500
    {client, Process.monitor(pid)}
  end

  defp unused(_), do: raise("unexpected dispatch")

  defp assert_unsafe(ctx) do
    assert {:error, :unsafe_endpoint} =
             Listener.start_link(
               identity: fn -> {:ok, ctx.identity} end,
               dispatch_local: &unused/1
             )
  end

  defp listen(ctx, dispatch \\ nil) do
    dispatch = dispatch || (&hello(&1, ctx.identity))

    start_supervised!(
      {Listener, identity: fn -> {:ok, ctx.identity} end, dispatch_local: dispatch}
    )
  end

  defp hello(request, identity) do
    meta = Map.merge(identity, %{captured_at: @started_at, duration_ms: 0})

    Envelope.success(request, meta, %{
      "started_at" => identity.started_at,
      "protocol_versions" => [1]
    })
  end

  defp hex(n), do: n |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
  defp address(ctx), do: %{family: :local, path: ctx.path}

  defp connect(ctx) do
    {:ok, client} = :socket.open(:local, :stream)
    :ok = :socket.connect(client, address(ctx), 500)
    client
  end

  defp encode(request) do
    {:ok, bytes} = Frame.encode(:request, request)
    bytes
  end

  defp frame(body), do: <<byte_size(body)::32, body::binary>>
  defp exchange(ctx, request), do: ctx |> send_request(request) |> reply()

  defp send_request(ctx, request) do
    client = connect(ctx)
    :ok = :socket.send(client, encode(request))
    client
  end

  defp reply(client) do
    assert {:ok, <<length::32>>} = :socket.recv(client, 4, 1500)
    assert length in 1..65_536
    assert {:ok, body} = :socket.recv(client, length, 500)
    assert {:ok, response} = Frame.decode_body(:response, body)
    response
  end

  defp assert_closed(client, timeout \\ 500) do
    assert :socket.recv(client, 1, timeout) in [{:error, :closed}, {:error, :econnreset}]
    :socket.close(client)
  end
end
