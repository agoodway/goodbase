defmodule GoodBase.WebMCP.Hooks do
  @moduledoc """
  Account policies and post-commit notifications for WebMCP. The host contributes
  providers at installation through GoodBase.CatalogContributions. Account hooks
  receive tool metadata only, never the submitted values or provider result.
  """
  @behaviour GoodBase.Hooks.Source

  alias GoodBase.Accounts.Scope
  alias GoodBase.Hooks
  alias GoodBase.Hooks.{Context, Definition}

  @impl true
  def hooks do
    [
      %Definition{
        key: "webmcp.call",
        version: 1,
        kind: :check,
        scope: :account,
        consumers: [:host, :plugin],
        input: %{"tool" => :string, "read_only" => :boolean}
      },
      %Definition{
        key: "webmcp.write",
        version: 1,
        kind: :check,
        scope: :account,
        consumers: [:host, :plugin],
        input: %{"tool" => :string}
      },
      %Definition{
        key: "webmcp.write.completed",
        version: 1,
        kind: :emit,
        scope: :account,
        consumers: [:host, :plugin],
        input: %{"tool" => :string, "write_id" => :string},
        source: "/webmcp/writes",
        delivery: [:live, :durable]
      }
    ]
  end

  @doc "Checks a validated invocation, including a write's second check at submission."
  @spec check_call(Scope.t(), map()) :: :ok | {:error, :unavailable}
  def check_call(scope, tool) do
    check(scope, "webmcp.call", %{"tool" => tool.name, "read_only" => tool.read_only})
  end

  @doc "Applies the account's write veto under the authorization lock."
  @spec check_write(Scope.t(), map()) :: :ok | {:error, :unavailable}
  def check_write(scope, tool), do: check(scope, "webmcp.write", %{"tool" => tool.name})

  defp check(scope, key, input) do
    case Hooks.check(Context.account!(scope), key, input) do
      :ok -> :ok
      {:error, _} -> {:error, :unavailable}
    end
  catch
    _, _ -> {:error, :unavailable}
  end

  @doc "Stages the receipt reference in the provider's transaction."
  @spec completed(Scope.t(), map()) :: :ok | {:error, :failed}
  def completed(scope, pending) do
    data = %{"tool" => pending.tool.name, "write_id" => pending.id}

    case Hooks.emit(Context.account!(scope), "webmcp.write.completed", data) do
      :ok -> :ok
      {:error, _} -> {:error, :failed}
    end
  end
end
