defmodule GoodBase.Deploy.GoodFlows do
  @moduledoc """
  Reports deployments to GoodFlows.

  `reporter/1` returns the runner's `report` function. On `:pinned` it makes sure a
  published release exists for the revision, fails this environment's older
  Goodbase deployments and starts the deployment, keyed by
  `"<deployment_id>:<generation>"`. On `:finished` it records the final status.
  The function never raises, prints one line per event on stderr and never prints
  response bodies or the key.

  Config holds `url` (origin), `project`, `key` and `deployment_url` (or `nil`), plus
  optional seams: `request` (`(method, url, headers, body | nil, timeout_ms ->
  {:ok, status, headers, body} | {:error, reason})`), `sleep` (`(ms -> any)`) and
  `now` (`(-> ms)`).
  """

  @revision ~r/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/
  @external ~r/\A[0-9a-f]{64}:([0-9]+)\z/
  @finals %{ok: "succeeded", setup: "succeeded", superseded: "failed"}
  @backoff [500, 1000, 2000, 4000]
  @budget 30_000
  @timeout 10_000

  @spec reporter(map()) :: (map() -> :ok)
  def reporter(config) do
    defaults = %{
      deployment_url: nil,
      request: &request/5,
      sleep: &Process.sleep/1,
      now: fn -> System.monotonic_time(:millisecond) end
    }

    config = Map.merge(defaults, config)

    fn event ->
      try do
        report(Map.put(config, :deadline, config.now.() + @budget), event)
      catch
        {:stop, line} -> warn(line)
        _, _ -> warn("GoodFlows: reporting failed; deployment not recorded.")
      end

      :ok
    end
  end

  defp report(c, %{event: :pinned, release: r}) do
    c = check(c, r, "deployment not recorded")
    body = %{version: r.revision, commit: r.revision}
    release = expect(c, "release", call(c, :post, "/releases", body), [200, 201])

    unless match?(%{"status" => "published"}, release),
      do: expect(c, "release publish", call(c, :post, "/releases/#{r.revision}/publish"), [200])

    sweep(c)
    %{"status" => status} = start(c)
    say(c, "recorded (#{status})")
  end

  defp report(c, %{event: :finished, release: r, result: result}) do
    c = check(c, r, "deployment stays in progress")

    case @finals[result] do
      nil ->
        warn("GoodFlows: deployment stays in progress; resume #{r.deployment_id} to finish it.")

      final ->
        case start(c) do
          %{"status" => "in_progress", "id" => id} ->
            path = "/deployments/#{seg(id)}/status"
            expect(c, "deployment status", call(c, :post, path, %{status: final}), [200])
            say(c, final)

          %{"status" => ^final} ->
            say(c, "already #{final}")

          %{"status" => other} ->
            say(c, "already #{other}; not changed")
        end
    end
  end

  defp report(_c, _event), do: :ok

  defp check(c, r, miss) do
    c = Map.merge(c, %{miss: miss, release: r})

    cond do
      not (is_binary(r.revision) and r.revision =~ @revision) ->
        stop(c, "revision is not a full git SHA")

      not (is_binary(r.environment) and byte_size(r.environment) in 1..64) ->
        stop(c, "environment name is empty or longer than 64 bytes")

      true ->
        c
    end
  end

  defp start(%{release: r} = c) do
    body = %{
      version: r.revision,
      environment: r.environment,
      external_id: "#{r.deployment_id}:#{r.generation}"
    }

    body = if c.deployment_url, do: Map.put(body, :url, c.deployment_url), else: body
    expect(c, "deployment start", call(c, :post, "/deployments", body), [200, 201])
  end

  defp sweep(%{release: r} = c) do
    query = URI.encode_query(environment: r.environment, status: "in_progress", limit: 200)

    with {200, rows} when is_list(rows) <- call(c, :get, "/deployments?" <> query) do
      for %{"id" => id, "external_id" => x} when is_binary(x) <- rows,
          [_, gen] <- [Regex.run(@external, x)],
          String.to_integer(gen) < r.generation,
          do: call(c, :post, "/deployments/#{seg(id)}/status", %{status: "failed"})
    end
  end

  defp expect(c, what, {status, data}, ok) when is_integer(status) do
    cond do
      status in ok -> data
      status in [401, 403] -> throw({:stop, "GoodFlows key rejected; deployment not recorded."})
      status == 409 -> stop(c, "#{what} conflicts with an existing GoodFlows record")
      true -> stop(c, "#{what} failed (HTTP #{status})")
    end
  end

  defp expect(c, what, _, _), do: stop(c, "#{what} failed (GoodFlows unreachable)")

  defp call(c, method, path, body \\ nil) do
    url = "#{String.trim_trailing(c.url, "/")}/api/v1/projects/#{seg(c.project)}#{path}"
    json = body && JSON.encode!(body)
    type = if json, do: [{"content-type", "application/json"}], else: []
    headers = [{"authorization", "Bearer #{c.key}"}, {"accept", "application/json"} | type]
    attempt(c, {method, url, headers, json}, @backoff)
  end

  defp attempt(c, {method, url, headers, json} = req, delays) do
    left = c.deadline - c.now.()

    reply =
      if left > 0,
        do: c.request.(method, url, headers, json, min(left, @timeout)),
        else: {:error, :budget}

    with {:retry, wait} <- retry(reply, delays),
         true <- c.now.() + wait < c.deadline do
      c.sleep.(wait)
      attempt(c, req, tl(delays))
    else
      _ -> result(reply)
    end
  end

  defp retry({:ok, status, _, _}, _) when status != 429 and status < 500, do: :done
  defp retry(_, []), do: :done

  defp retry(reply, [delay | _]) do
    with {:ok, _, headers, _} <- reply,
         {_, value} <- List.keyfind(headers, "retry-after", 0),
         {seconds, ""} when seconds >= 0 <- Integer.parse(String.trim(value)) do
      {:retry, seconds * 1000}
    else
      _ -> {:retry, delay}
    end
  end

  defp result({:ok, status, _, body}) when is_integer(status) do
    case JSON.decode(body) do
      {:ok, %{"data" => data}} -> {status, data}
      _ -> {status, nil}
    end
  end

  defp result(_), do: {:error, :unreachable}

  @doc false
  def request(method, url, headers, body, timeout) do
    # The CLI runs with `mix run --no-start`, so nothing has started these yet.
    {:ok, _} = Application.ensure_all_started([:inets, :ssl])

    url = String.to_charlist(url)
    hs = for {k, v} <- headers, k != "content-type", do: {~c"#{k}", ~c"#{v}"}
    # httpc takes a body for every POST, including publish, which reads none.
    req = if method == :post, do: {url, hs, ~c"application/json", body || ""}, else: {url, hs}
    opts = [timeout: timeout, connect_timeout: timeout, autoredirect: false] ++ ssl(url)

    case :httpc.request(method, req, opts, body_format: :binary) do
      {:ok, {{_, status, _}, rh, rb}} ->
        {:ok, status, for({k, v} <- rh, do: {String.downcase("#{k}"), "#{v}"}), rb}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp ssl(~c"https:" ++ _) do
    match = :public_key.pkix_verify_hostname_match_fun(:https)

    [
      ssl: [
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get(),
        customize_hostname_check: [match_fun: match]
      ]
    ]
  end

  defp ssl(_), do: []

  defp seg(value), do: URI.encode_www_form("#{value}")
  defp stop(c, text), do: throw({:stop, "GoodFlows: #{text}; #{c.miss}."})

  defp say(%{release: r}, text),
    do:
      warn("GoodFlows: #{r.environment} deployment of #{String.slice(r.revision, 0, 7)} #{text}.")

  defp warn(line), do: IO.puts(:stderr, line)
end
