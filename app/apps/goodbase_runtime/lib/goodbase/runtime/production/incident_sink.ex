defmodule GoodBase.Runtime.IncidentSink do
  @moduledoc """
  Structural contract for an optional local incident adapter. An implementation
  exports these functions without depending on Runtime. The caller owns the
  transaction and rechecks the sealed incident and system grant before attach.
  Implementations key retries by incident, verify exact tenant and occurrence,
  and never recreate removed links. No event payload crosses this boundary.
  """

  alias GoodBase.Runtime.Production.Fields

  @type tenant :: %{deployment: binary(), account_id: binary()}
  @type failure :: %{
          runtime_id: binary(),
          epoch: binary(),
          root_id: binary(),
          trigger_event_id: binary()
        }
  @type attachment :: %{
          incident_id: binary(),
          rule_id: binary(),
          triggered_at: DateTime.t(),
          target: {:existing, failure()} | {:local_performance, binary()}
        }
  @type link ::
          {:linked, binary()} | :off | :unavailable | :pending | :unmatched | :failed | :removed

  @callback capabilities(tenant()) :: [:existing | :local_performance] | :unavailable
  @callback attach(tenant(), attachment()) :: link()
  @doc "Verify the exact occurrence before Runtime searches its own scoped link table."
  @callback reverse_lookup(tenant(), occurrence_id :: binary()) ::
              :ok | :not_found | :unsupported | :unavailable
  @callback status(tenant(), incident_id :: binary(), occurrence_id :: binary()) :: link()

  @doc "Checks exports on an already loaded, operator-selected adapter without loading it."
  @spec available?(term()) :: boolean()
  def available?(module) when is_atom(module) do
    Enum.all?(__MODULE__.behaviour_info(:callbacks), fn {name, arity} ->
      function_exported?(module, name, arity)
    end)
  end

  def available?(_), do: false

  @doc "Reverse reads require a live adapter and exact scoped occurrence confirmation."
  @spec reverse_status(term(), term()) :: :ok | :not_found | :unsupported
  def reverse_status(capabilities, result) when result in [:ok, :not_found] do
    if supported?(capabilities), do: result, else: :unsupported
  end

  def reverse_status(_, _), do: :unsupported

  defp supported?(modes),
    do:
      modes in [
        [:existing],
        [:local_performance],
        [:existing, :local_performance],
        [:local_performance, :existing]
      ]

  @doc "Suppresses historical IDs unless the requested sink can revalidate the link."
  @spec project(atom(), term(), link()) :: link()
  def project(:off, _, _), do: :off

  def project(mode, capabilities, link)
      when mode in [:existing, :local_performance] and is_list(capabilities) do
    if supported?(capabilities) and mode in capabilities, do: checked(link), else: :unavailable
  end

  def project(_, _, _), do: :unavailable

  defp checked({:linked, id} = link) do
    if Fields.uuid?(id), do: link, else: :unavailable
  end

  defp checked(state) when state in [:unavailable, :pending, :unmatched, :failed, :removed],
    do: state

  defp checked(_), do: :unavailable
end
