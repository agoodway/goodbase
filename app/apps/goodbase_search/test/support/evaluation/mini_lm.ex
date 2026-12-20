defmodule GoodBase.SearchExample.MiniLM do
  @moduledoc false
  @behaviour Torus.Embedding
  def embedding_model(_), do: "Xenova/all-MiniLM-L6-v2@751bff37182d3f1213fa05d7196b954e230abad9"

  def start(model_dir) do
    port =
      Port.open({:spawn_executable, System.find_executable("python3")}, [
        :binary,
        :exit_status,
        {:packet, 4},
        {:args, [Path.join(__DIR__, "mini_lm.py"), model_dir]}
      ])

    Process.put(__MODULE__, port)
  end

  def generate(texts, _) do
    port = Process.get(__MODULE__)
    Port.command(port, Jason.encode!(texts))

    receive do
      {^port, {:data, json}} -> Enum.map(Jason.decode!(json), &Pgvector.new/1)
      {^port, {:exit_status, status}} -> raise "Local MiniLM exited with status #{status}"
    after
      15_000 -> raise "Local MiniLM timed out"
    end
  end
end
