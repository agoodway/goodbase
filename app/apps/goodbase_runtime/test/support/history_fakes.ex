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
end
