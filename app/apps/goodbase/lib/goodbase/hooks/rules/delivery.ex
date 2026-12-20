defmodule GoodBase.Hooks.RuleEngine.Delivery do
  @moduledoc "Composes a local rule fence with the host's existing non-rule gate."
  alias GoodBase.Authorization
  alias GoodBase.Authorization.Execution
  alias GoodBase.Hooks.RuleEngine.{Compiler, Lineage, Mapper, Store}
  alias GoodBase.Hooks.Signals
  alias GoodBase.Plugins.Activation
  alias GoodBase.Repo

  @doc "Uses the supplied effect gate for ordinary handlers and the rule gate for rule targets."
  def compose(gate) when is_function(gate, 3) do
    fn e, t, deliver ->
      if is_nil(t.rule), do: gate.(e, t, deliver), else: with_effect(e, t, deliver)
    end
  end

  @doc "Locks the account and enabled rule revision during delivery or delegates a plugin target."
  def with_effect(e, %{rule: nil} = t, deliver), do: Activation.with_local_effect(e, t, deliver)

  def with_effect(e, %{rule: r}, deliver) do
    transaction(fn ->
      with true <- e.account_id == r.account_id,
           :ok <- GoodBase.Plugins.Store.access(e.account_id),
           %{enabled: true, hook_key: key, revision: rev} when key == e.key and rev == r.revision <-
             Store.get(e.account_id, r.id, :share) do
        deliver.()
      else
        {:error, _} = error -> error
        _ -> {:error, :stale_binding}
      end
    end)
  end

  defp transaction(fun) do
    case Repo.transact(fn -> wrap(fun.()) end) do
      {:ok, :applied} -> :ok
      error -> error
    end
  end

  defp wrap(:ok), do: {:ok, :applied}
  defp wrap({:error, _} = error), do: error
  defp wrap(_), do: {:error, {:reject, :invalid}}

  @doc "Resolves a membership grant and pins its generation after checking the mapped resource."
  def grant(ctx, c, inputs) do
    with {:ok, {:membership, id}, ref} <- c.module.grant(ctx, inputs),
         {:ok, s} <- Execution.load(ctx.account_id, {:membership, id}, {c.resolver, ref}),
         {:ok, _} <- Authorization.authorize(s, c.permission, resource(c, inputs)) do
      pin = authority(s, id, ref)
      Compiler.bounded!(pin)
      {:ok, pin}
    else
      {:error, :unavailable} = error -> error
      _ -> {:error, :unauthorized}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    :invalid -> {:error, :invalid}
  end

  defp authority(s, id, ref),
    do: %{
      "membership" => id,
      "ref" => ref,
      "grant_id" => s.execution.grant.grant_id,
      "generation" => s.execution.grant.generation
    }

  defp resource(c, inputs), do: %{action: c.handler.id, inputs: inputs}

  @doc "Reauthorizes the action in the same transaction as its local effect."
  def protected(scope, c, inputs, fun) do
    case Authorization.permission_transaction(scope, c.permission, resource(c, inputs), fn _ ->
           wrap(fun.())
         end) do
      {:ok, :applied} -> :ok
      {:error, :unauthorized} -> {:error, {:reject, :forbidden}}
      error -> error
    end
  end

  @doc "Checks the frozen inputs, lineage and current execution grant before invoking the action."
  def handle(e, %{rule: r} = t, index) do
    with true <- Repo.managed_transaction?(),
         %{handler: %{kind: :emit}} = c <- index[{e.key, r.action_id}],
         true <- Lineage.valid?(r.lineage, r.id),
         true <- r.version == c.handler.action_version and r.provider == c.handler.action_provider,
         true <- Mapper.valid?(r.inputs, c.inputs),
         %{"membership" => id, "ref" => ref} <- r.grant,
         {:ok, s} <- Execution.load(e.account_id, {:membership, id}, {c.resolver, ref}),
         true <- authority(s, id, ref) == r.grant do
      protected(s, c, r.inputs, fn ->
        invoke(c, s, e, t, r)
      end)
    else
      {:error, :unavailable} = error -> error
      {:error, :unauthorized} -> {:error, {:reject, :forbidden}}
      _ -> {:error, {:reject, :invalid}}
    end
  end

  defp invoke(c, s, e, t, r) do
    Lineage.within(r.lineage, fn ->
      c.module.execute(s, r.inputs, %{
        effect_key: Signals.effect_key(e, t),
        event_id: e.id,
        lineage: r.lineage
      })
    end)
  end
end
