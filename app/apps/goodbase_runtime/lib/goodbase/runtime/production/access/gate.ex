defmodule GoodBase.Runtime.Production.Access.Gate do
  @moduledoc """
  Internal production read boundary. The trusted composition supplies a parsed
  policy, live pin and UTC clock, an AUDIT callback bound to one server request,
  and a handler that returns projected data without sending it. Ingress must
  also cover pre-auth halts. Only a committed attempt can enter dispatch.
  """

  alias GoodBase.Runtime.Production.Access.{Page, Principal}
  alias GoodBase.Runtime.Production.{Fields, Ledger, Policy, TenantGrant}

  @typedoc "An authenticated API connection, or a superadmin on an admin page."
  @type caller :: Plug.Conn.t() | Page.t()
  @type request :: %{
          deployment: binary(),
          operation: atom(),
          reason: atom(),
          runtime_id: binary() | nil
        }
  @type sources :: %{
          pin: (-> Policy.pin()),
          now: (-> DateTime.t()),
          ledger:
            (atom(), TenantGrant.grant() | nil -> :ok | {:error, term()})
            | (atom(), TenantGrant.grant() | nil, map() -> :ok | {:error, term()})
        }
  @type result :: {:ok, :complete | :partial, term()} | {:error, atom()}

  @doc """
  Runs a single read. The ledger receives :attempt and one closed disposition,
  never the request, bearer or payload. Recheck after work and again if the
  terminal commit took place while authority was being revoked.
  """
  @spec read(Policy.t(), caller(), request(), sources(), (TenantGrant.grant() ->
                                                            result()
                                                            | {:ok, atom(), term(), map()})) ::
          result()
  def read(policy, caller, request, sources, work) do
    resolve = fn -> grant(policy, caller, request, sources) end

    with :ok <- commit(sources, :attempt, nil) do
      case resolve.() do
        {:ok, grant} -> dispatch(grant, resolve, sources, work)
        {:error, reason} -> finish(sources, nil, reason)
      end
    end
  end

  defp grant(
         policy,
         caller,
         %{deployment: _, operation: _, reason: _, runtime_id: _} = request,
         sources
       )
       when map_size(request) == 4 do
    with {:ok, principal} <- Principal.resolve(caller),
         active when is_map(active) <- sources.pin.(),
         true <- active === Policy.pin(policy),
         now <- sources.now.(),
         true <- Fields.utc?(now) do
      TenantGrant.read(policy, active, TenantGrant.bind(request, principal), principal, now)
    else
      {:error, reason} when reason in [:forbidden, :store_unavailable] -> {:error, reason}
      _ -> {:error, :policy_unavailable}
    end
  catch
    _, _ -> {:error, :policy_unavailable}
  end

  defp grant(_, _, _, _), do: {:error, :invalid_request}

  defp dispatch(grant, resolve, sources, work) do
    with {:ok, status, data, summary} <- run(work, grant),
         :ok <- recheck(resolve, grant) do
      deliver(sources, grant, status, data, summary, resolve)
    else
      {:error, reason} -> finish(sources, grant, reason)
    end
  end

  defp deliver(sources, grant, status, data, summary, resolve) do
    with {:ok, ^status} <- finish(sources, grant, status, summary),
         :ok <- recheck(resolve, grant) do
      {:ok, status, data}
    end
  end

  defp run(work, grant) do
    case work.(grant) do
      {:ok, status, data} when status in [:complete, :partial] ->
        {:ok, status, data, %{}}

      {:ok, status, _, summary} = result
      when is_map(summary) and status in [:complete, :partial] ->
        result

      {:error, reason} when reason not in [:complete, :partial] ->
        Ledger.delivery(reason, :ok, :ok)

      _ ->
        {:error, :store_unavailable}
    end
  catch
    _, _ -> {:error, :interrupted}
  end

  defp recheck(resolve, grant) do
    case resolve.() do
      {:ok, ^grant} -> :ok
      {:ok, _} -> {:error, :forbidden}
      error -> error
    end
  end

  defp finish(sources, grant, outcome, summary \\ %{}) do
    Ledger.delivery(outcome, :ok, commit(sources, outcome, grant, summary))
  end

  defp commit(sources, outcome, grant, summary \\ %{}) do
    write = sources.ledger

    result =
      if is_function(write, 3), do: write.(outcome, grant, summary), else: write.(outcome, grant)

    case result do
      :ok -> :ok
      _ -> {:error, :audit_unavailable}
    end
  catch
    _, _ -> {:error, :audit_unavailable}
  end
end
