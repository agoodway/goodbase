defmodule GoodBase.Runtime.Production.Directory.Forward do
  @moduledoc """
  Internal single-hop capability protocol over a trusted authenticated, encrypted
  transport. The adapter must bound and decode into closed values, never deserialize
  external Erlang terms. Deterministic term encoding is only used locally for MACs.
  The dedicated 32-byte deployment secret never enters a message.
  """

  alias GoodBase.Runtime.Production.Directory.Request
  alias GoodBase.Runtime.Production.{Fields, Policy, TenantGrant}

  @ttl_us 2_000_000

  @type transport :: %{
          mode: :authenticated_encrypted,
          key: binary(),
          reachable?: (binary() -> boolean()),
          send: (binary(), map() -> term()),
          claim: (binary(), binary(), integer() -> :ok | :error)
        }

  @doc "Both ends require the encrypted transport contract, including replay protection."
  @spec enabled?(term()) :: boolean()
  def enabled?(%{
        mode: :authenticated_encrypted,
        key: <<_::256>>,
        reachable?: reachable,
        send: send,
        claim: claim
      }) do
    is_function(reachable, 1) and is_function(send, 2) and is_function(claim, 3)
  end

  def enabled?(_), do: false

  @doc "Send exactly once. The reply MAC binds the entire original request and result."
  @spec dispatch(map(), TenantGrant.grant(), map()) :: term()
  def dispatch(%{transport: transport} = directory, grant, request) do
    issued = now(directory)

    claims = %{
      grant: grant,
      request: request,
      nonce: :crypto.strong_rand_bytes(16),
      issued: issued,
      expiry: issued + @ttl_us
    }

    tag = mac(transport, {:request, claims})
    packet = %{claims: claims, tag: tag}

    with %{result: result, tag: reply} <- transport.send.(grant.binding.runtime_id, packet),
         true <- valid?(transport, {:response, tag, result}, reply),
         :ok <- current(directory, claims) do
      result
    else
      {:error, :deadline} -> {:error, :deadline}
      _ -> {:error, :node_unavailable}
    end
  end

  @doc "Validate audience and time, then atomically consume the nonce before target work."
  @spec accept(map(), term(), (TenantGrant.grant(), map() -> term())) :: map() | {:error, atom()}
  def accept(%{transport: transport} = directory, %{claims: claims, tag: tag} = packet, run)
      when map_size(packet) == 2 do
    with true <- enabled?(transport),
         true <- :erlang.external_size(claims) <= 4_096,
         true <- valid?(transport, {:request, claims}, tag),
         :ok <- audience(directory, claims),
         :ok <- current(directory, claims),
         :ok <- transport.claim.(directory.runtime_id, claims.nonce, claims.expiry),
         :ok <- current(directory, claims) do
      result = run.(claims.grant, claims.request)

      with :ok <- current(directory, claims) do
        %{result: result, tag: mac(transport, {:response, tag, result})}
      end
    else
      {:error, :deadline} -> {:error, :deadline}
      _ -> {:error, :forbidden}
    end
  end

  def accept(_, _, _), do: {:error, :forbidden}

  defp audience(%{runtime_id: boot, policy: policy}, %{
         grant: %{binding: %{runtime_id: boot} = reader, policy: pin},
         request: %{request_id: id, params: args} = request,
         nonce: <<_::128>>
       }) do
    with true <- pin === Policy.pin(policy),
         {:ok, ^request} <- Request.normalize(reader, id, args),
         do: :ok
  end

  defp audience(_, _), do: :error

  defp current(directory, %{issued: issued, expiry: expiry})
       when is_integer(issued) and expiry === issued + @ttl_us do
    if now(directory) in issued..(expiry - 1), do: :ok, else: {:error, :deadline}
  end

  defp current(_, _), do: :error

  defp now(directory) do
    now = directory.clock.()
    true = Fields.utc?(now)
    DateTime.to_unix(now, :microsecond)
  end

  defp valid?(transport, message, <<_::256>> = tag),
    do: :crypto.hash_equals(mac(transport, message), tag)

  defp valid?(_, _, _), do: false

  defp mac(transport, message) do
    bytes = :erlang.term_to_binary({:goodbase_route_v1, message}, [:deterministic])
    :crypto.mac(:hmac, :sha256, transport.key, bytes)
  end
end
