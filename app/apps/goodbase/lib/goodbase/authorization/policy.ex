defmodule GoodBase.Authorization.Policy do
  @moduledoc """
  Additional restrictions evaluated only after a grant. Native checks are
  host-only because policy also guards plugin and rule administration, which
  require an exclusive activation lock after authorization.
  """
  @behaviour GoodBase.Hooks.Source

  alias GoodBase.Accounts.Scope
  alias GoodBase.{DomainExtensions, Hooks}
  alias GoodBase.Hooks.{Context, Definition, Dispatcher, Error, Runtime}

  @key "authorization.policy.check"
  @type decision :: :allow | :deny | {:deny, term()} | :continue
  @callback authorize(Scope.t(), String.t(), term()) :: decision()

  @impl true
  def hooks do
    [
      %Definition{
        key: @key,
        version: 1,
        kind: :check,
        scope: :account,
        consumers: [:host],
        input: %{"permission" => :string}
      }
    ]
  end

  defp policies,
    do: DomainExtensions.entries(GoodBase.Authorization, :policies, :extra_authorization_policies)

  @doc "Validates policy modules."
  @spec validate!() :: :ok
  def validate!, do: DomainExtensions.validate!(policies(), __MODULE__)

  @doc "Rejects a second registration of a configured policy."
  @spec validate_overlap!(Runtime.t()) :: :ok
  def validate_overlap!(rt), do: validate_overlap!(rt, policies())

  defp validate_overlap!(rt, modules) do
    for h <- Map.get(rt.catalog.handlers, @key, []),
        {mod, slot} <- Enum.with_index(modules),
        {mod, :authorize} in h.legacy or
          (h.owner == :host and h.id == "policy.authorize.slot_#{slot}") do
      raise ArgumentError,
            "#{@key} #{inspect(h.provider)} #{h.id} overlaps policy slot #{slot} #{inspect(mod)}.authorize/3"
    end

    :ok
  end

  @doc "Evaluates configured policies, halting on the first denial."
  @spec check(Scope.t(), String.t(), term()) :: :ok | {:error, term()}
  def check(scope, permission, resource) do
    rt = Hooks.runtime()
    modules = policies()

    if modules == [] and not Map.has_key?(rt.catalog.handlers, @key) do
      :ok
    else
      :ok = validate_overlap!(rt, modules)
      ctx = %Context{scope: scope, account_id: scope.account && scope.account.id}

      guarded_check(rt, modules, ctx, permission, resource)
    end
  end

  defp guarded_check(rt, modules, ctx, permission, resource) do
    guard = {__MODULE__, ctx.account_id, Scope.principal(ctx.scope), permission}

    if Process.get(guard) do
      {:error, :unauthorized}
    else
      Process.put(guard, true)

      try do
        with :ok <- legacy(modules, ctx.scope, permission, resource) do
          native(rt, ctx, permission)
        end
      after
        Process.delete(guard)
      end
    end
  end

  defp legacy(modules, scope, permission, resource) do
    Enum.reduce_while(modules, :ok, fn policy, :ok ->
      case policy.authorize(scope, permission, resource) do
        decision when decision in [:allow, :continue] -> {:cont, :ok}
        :deny -> {:halt, {:error, :unauthorized}}
        {:deny, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp native(rt, ctx, permission) do
    if Map.has_key?(rt.catalog.handlers, @key) do
      case Dispatcher.check(rt, ctx, @key, %{"permission" => permission}) do
        {:error, %Error{code: :rejected, reason: reason}} -> {:error, reason}
        result -> result
      end
    else
      :ok
    end
  end
end
