defmodule Fake do
  @behaviour GoodBase.Deploy.Adapter
  def migration_mode, do: :explicit
  def preflight(t, r), do: call(t, :preflight, :ok, r)
  def prepare(t), do: call(t, :prepare, {:ok, t.artifact})
  def run(t, r, phase), do: call(t, phase, :ok, r)
  def rollout(t, r), do: call(t, :rollout, :ok, r)
  def await_ready(t, r), do: call(t, :await_ready, :ok, r)

  def setup_check(t, r), do: call(t, :setup_check, {:ok, 0, setup_report()}, r)

  def setup_report(strict \\ false, pending \\ []) do
    JSON.encode!(%{
      version: 1,
      mode: "check",
      strict: strict,
      error: nil,
      providers: [%{key: "payments", label: "Payments", steps: []}],
      pending: for(s <- pending, do: %{provider: "payments", step: s}),
      fixes: []
    })
  end

  def status(t) do
    r = t.release

    machine = %{
      digest: r.digest,
      revision: r.revision,
      checks: :passed,
      state: :running,
      group: :web
    }

    call(
      t,
      :status,
      {:ok,
       %{
         release: r,
         postdeploy: :ok,
         machines: [machine, %{machine | group: :worker}, %{machine | state: :stopped}]
       }},
      r
    )
  end

  defp call(t, step, default, r \\ nil) do
    send(t.owner, {step, r})
    t.respond.(step, default)
  end
end

defmodule Provider do
  @behaviour GoodBase.Deploy.Adapter
  def migration_mode, do: :provider
  defdelegate preflight(t, r), to: Fake
  defdelegate prepare(t), to: Fake
  defdelegate rollout(t, r), to: Fake
  defdelegate await_ready(t, r), to: Fake
  defdelegate run(t, r, p), to: Fake
  defdelegate status(t), to: Fake
  defdelegate setup_check(t, r), to: Fake
end
