defmodule GoodBase.Issues.FailureRef do
  @moduledoc """
  Private rendezvous for LiveView handle_event exceptions. A loaded, trusted
  :trusted_failure_provider must export available?(tenant) and return
  {:ok, tenant, failure} from failure_reference(telemetry_span_context).
  Both handlers must resolve the same server-issued identity in either order.
  The provider must be local, nonblocking and independent of Logger metadata.
  """

  alias GoodBase.Issues.Occurrence
  alias GoodBase.Repo

  @type tenant :: %{deployment: binary(), account_id: Ecto.UUID.t()}
  @type key :: {tenant(), binary()}
  @opts [mode: :savepoint, log: false, telemetry_event: nil]

  @doc "Checks the trusted provider's support for this tenant."
  @spec available?(tenant()) :: boolean()
  def available?(tenant) do
    provider = provider()

    is_atom(provider) and function_exported?(provider, :failure_reference, 1) and
      function_exported?(provider, :available?, 1) and provider.available?(tenant) == true
  catch
    _, _ -> false
  end

  @doc "Projects a server span to a scoped digest for the local queue only."
  @spec capture(term(), term()) :: key() | nil
  def capture(span, account_id) when is_reference(span) and is_binary(account_id) do
    with provider when is_atom(provider) <- provider(),
         true <- function_exported?(provider, :failure_reference, 1),
         {:ok, %{account_id: ^account_id} = tenant, failure} <- provider.failure_reference(span),
         true <- tenant?(tenant) and available?(tenant),
         digest when is_binary(digest) <- digest(failure) do
      {tenant, digest}
    else
      _ -> nil
    end
  catch
    _, _ -> nil
  end

  def capture(_, _), do: nil

  defp provider, do: Application.get_env(:goodbase_issues, :trusted_failure_provider)

  @doc "Requires a deployment and a canonical account UUID."
  @spec tenant?(term()) :: boolean()
  def tenant?(%{deployment: deployment, account_id: id} = tenant) when map_size(tenant) == 2,
    do: label?(deployment) and uuid?(id)

  def tenant?(_), do: false

  @doc "Checks the bounded operator alias grammar."
  @spec label?(term()) :: boolean()
  def label?(s),
    do:
      is_binary(s) and byte_size(s) in 1..96 and
        Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_.-]*\z/, s)

  @doc "Accepts canonical lowercase UUIDs only."
  @spec uuid?(term()) :: boolean()
  def uuid?(s), do: is_binary(s) and byte_size(s) == 36 and Ecto.UUID.cast(s) == {:ok, s}

  @doc "Hashes a complete fixed-width failure identity, rejecting extra fields."
  @spec digest(term()) :: binary() | nil
  def digest(
        %{runtime_id: runtime, epoch: epoch, root_id: root, trigger_event_id: event} = failure
      )
      when map_size(failure) == 4 do
    if id?(runtime, "ri_") and id?(epoch, "ep_") and id?(root, "root_") and id?(event, "ev_") do
      :crypto.hash(:sha256, [runtime, epoch, root, event])
    end
  end

  def digest(_), do: nil

  @doc "Checks an opaque ID namespace and its 32 lowercase hex digits."
  @spec id?(term(), binary()) :: boolean()
  def id?(id, prefix) when is_binary(id) and byte_size(id) == byte_size(prefix) + 32 do
    case id do
      <<^prefix::binary, hex::binary>> -> Regex.match?(~r/\A[0-9a-f]{32}\z/, hex)
      _ -> false
    end
  end

  def id?(_, _), do: false

  @doc "Records the first occurrence or marks the reference ambiguous until expiry."
  @spec store(key(), Occurrence.t()) :: :ok
  def store({%{deployment: dep, account_id: account}, key}, %Occurrence{
        account_id: account,
        id: id
      }) do
    # Take the deployment lock before starting the count statement's snapshot.
    # Each statement uses a savepoint so even a missing table leaves the issue intact.
    with {:ok, _} <- Repo.query("SELECT pg_advisory_xact_lock(61317, hashtext($1))", [dep], @opts),
         {:ok, _} <-
           Repo.query(
             "DELETE FROM issues_failure_refs WHERE deployment = $1 AND expires_at <= clock_timestamp()",
             [dep],
             @opts
           ) do
      Repo.query(
        """
        INSERT INTO issues_failure_refs (deployment, account_id, failure_key, occurrence_id)
        SELECT $1::varchar, $2::uuid, $3::bytea, $4::uuid
        WHERE (SELECT count(*) FROM issues_failure_refs WHERE deployment = $1) < 1000
           OR EXISTS (SELECT FROM issues_failure_refs
                      WHERE deployment = $1 AND account_id = $2 AND failure_key = $3)
        ON CONFLICT (deployment, account_id, failure_key)
        DO UPDATE SET occurrence_id = NULL
        """,
        [dep, Ecto.UUID.dump!(account), key, Ecto.UUID.dump!(id)],
        @opts
      )
    end

    :ok
  catch
    _, _ -> :ok
  end

  def store(_, _), do: :ok

  @doc "Locks the exact unexpired mapping for the attachment transaction."
  @spec lookup(tenant(), binary()) :: {:linked, Ecto.UUID.t()} | :pending | :unmatched
  def lookup(tenant, key) do
    result =
      Repo.query!(
        """
        SELECT occurrence_id FROM issues_failure_refs
        WHERE deployment = $1 AND account_id = $2 AND failure_key = $3
          AND expires_at > clock_timestamp()
        FOR UPDATE
        """,
        [tenant.deployment, Ecto.UUID.dump!(tenant.account_id), key],
        @opts
      )

    case result.rows do
      [] -> :pending
      [[nil]] -> :unmatched
      [[id]] -> {:linked, Ecto.UUID.load!(id)}
    end
  end
end
