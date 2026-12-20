defmodule GoodBase.SpendingFixtures do
  @moduledoc false
  alias GoodBase.{Repo, Spending, TestEnv}

  def install(operations, opts \\ []) do
    TestEnv.put_env_on_exit(:goodbase, __MODULE__, self())
    TestEnv.put_env_on_exit(:goodbase, Spending, Keyword.put(opts, :operations, operations))
  end

  def operation(category, overrides \\ %{}) do
    Map.merge(
      %{
        adapter: __MODULE__,
        category: category,
        permission: "files:view",
        authority: nil,
        provider: "recording",
        project: "fixture",
        sku: "tiny",
        rule: nil,
        version: "v1",
        policy: %{classification: "public", redaction: "strict", tools: []},
        timeout: 5,
        maximum: %{"tokens" => 10},
        price_ceiling: 10,
        lifetime: %{"money" => 100, "calls" => 10},
        lines: %{"tokens" => %{"rate" => 1, "increment" => 1, "minimum" => 0, "block" => 1}},
        starts: 0,
        ends: 4_000_000_000,
        secret: String.duplicate("s", 32)
      },
      overrides
    )
  end

  def service_operation(category, permission, authority),
    do: operation(category, %{permission: permission, authority: authority})

  def authorize(_, _), do: :ok
  def bound(_, _), do: {:ok, %{"tokens" => 10}}

  def send_once(request, limits, id) do
    send(
      Application.fetch_env!(:goodbase, __MODULE__),
      {:sent, self(), id, limits, Repo.in_transaction?()}
    )

    respond(request, id)
  end

  defp respond(:barrier, id) do
    receive do
      {:release, ^id, result} -> respond(result, id)
    after
      5000 -> {:unknown, nil}
    end
  end

  defp respond(:unknown, _), do: {:unknown, nil}
  defp respond(:free, id), do: {:unbilled, "recording-" <> id}

  defp respond(n, id) when is_integer(n),
    do: {:confirmed, :success, %{"tokens" => n}, "recording-" <> id}

  def quote(op),
    do: %{
      "lines" => op.lines,
      "provider" => op.provider,
      "project" => op.project,
      "version" => op.version,
      "maximum" => Map.merge(op.maximum, %{"money" => op.price_ceiling, "calls" => 1})
    }

  def receipt(state)
      when state in ~w(reserved sending uncertain confirmed unbilled estimated cancelled) do
    %{
      id: Ecto.UUID.generate(),
      revision: 1,
      state: state,
      period: ~D[2026-12-01],
      units: if(state in ~w(cancelled unbilled), do: %{}, else: %{"money" => 10, "calls" => 1})
    }
  end
end
