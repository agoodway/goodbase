defmodule GoodBase.Runtime.History.Fakes do
  @moduledoc false
  @dir Path.expand("../fixtures/history_v1", __DIR__)

  def fixture(name), do: Path.join(@dir, name <> ".json") |> File.read!() |> Jason.decode!()

  defmodule Feature do
    @moduledoc false
    alias GoodBase.Runtime.History.Fakes

    def operations, do: ~w(history.status history.page history.get history.context)

    def normalize(op, params) do
      if sample(op)["request"]["params"] == params,
        do: {:ok, params},
        else: {:error, :invalid_request}
    end

    def valid?(op, data), do: sample(op)["response"]["data"] == data

    def handle(_, op, _) do
      response = sample(op)["response"]
      {:ok, response["data"], response["coverage"]["gaps"]}
    end

    defp sample("history." <> name), do: Fakes.fixture("valid")[name]
  end

  defmodule Projection do
    @moduledoc false
    def project(source, %{"source" => source} = record), do: {:ok, record}
    def project(_, _), do: :drop
  end

  defmodule Store do
    @moduledoc false
    alias GoodBase.Runtime.History.Fakes

    def offer(record) do
      send(self(), {:offered, record})
      :ok
    end

    def page(_filters, _deadline_ms), do: sample("page")
    def get("l_2", _deadline_ms), do: sample("get")
    def get(_, _), do: {:error, :not_found}
    def context("l_2", 1, 1, _deadline_ms), do: sample("context")
    def context(_, _, _, _), do: {:error, :not_found}
    def status, do: sample("status")
    defp sample(name), do: {:ok, Fakes.fixture("valid")[name]["response"]["data"]}
  end

  defmodule Debug do
    @moduledoc false
    def page(_filters, _deadline_ms), do: {:error, :unavailable}
    def get(_id, _deadline_ms), do: {:error, :unavailable}
    def context(_anchor, _before, _after_count, _deadline_ms), do: {:error, :unavailable}
    def status, do: {:error, :unavailable}
  end

  defmodule Cursor do
    @moduledoc false
    def encode(position, key), do: Plug.Crypto.sign(key, "test-history", position)

    def decode(token, key) do
      case Plug.Crypto.verify(key, "test-history", token) do
        {:ok, position} -> {:ok, position}
        _ -> {:error, :invalid_cursor}
      end
    end
  end
end
