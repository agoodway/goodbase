defmodule GoodBase.Runtime.Production.Reads.Envelope do
  @moduledoc "The production JSON envelope and its separate payload-free audit summary."
  alias GoodBase.Runtime.Contract.Frame
  alias GoodBase.Runtime.Production.{Policy, TenantGrant}

  @codes ~w(incomplete dropped eviction expired sampling attribution_loss collector_overflow byte_limit truncation clock_uncertainty)a

  @doc "Construct the closed production header from the authorized operation."
  @spec build(TenantGrant.grant(), map(), map()) :: map()
  def build(grant, request, result) do
    reader = grant.binding
    examples? = reader.operation == :operation_examples

    %{
      "version" => 1,
      "ok" => true,
      "error" => nil,
      "profile" => "production",
      "schema" =>
        if(examples?, do: "runtime.operation_examples.v1", else: "runtime.production.v1"),
      "redaction" => if(examples?, do: "prod-operation-v1", else: "prod-v1"),
      "worktree_id" => nil,
      "runtime_id" => reader.runtime_id,
      "operation" => Atom.to_string(reader.operation),
      "deployment" => reader.deployment,
      "request_id" => request.request_id,
      "captured_at" => DateTime.to_iso8601(request.now),
      "duration_ms" => System.monotonic_time(:millisecond) - request.start,
      "as_of" => result.as_of,
      "next_cursor" => result.next_cursor,
      "status" => if(result.coverage["complete"], do: "complete", else: "partial"),
      "coverage" => result.coverage,
      "omitted" => result.omitted,
      "data" => result.data
    }
  end

  @doc "Only positively verified coverage may be marked complete."
  @spec coverage(binary(), [atom()], list() | nil) :: map()
  def coverage(scope, codes, interval \\ nil) do
    gaps =
      for code <- Enum.uniq(codes),
          do: %{"code" => Atom.to_string(code), "source" => nil, "omitted" => nil}

    %{
      "scope" => scope,
      "complete" => gaps == [],
      "gaps" => gaps,
      "truncated" => :truncation in codes or :byte_limit in codes,
      "requested" => interval,
      "observed" => nil,
      "intervals" => nil,
      "sources" => %{"liveview" => "unverified", "db" => "unverified", "trace" => "disabled"}
    }
  end

  @doc "Measure the final compact encoding, including the envelope."
  @spec size(map(), Policy.t()) :: {:ok, non_neg_integer()} | {:error, :store_unavailable}
  def size(envelope, policy) do
    with {:ok, <<bytes::32, _::binary>>} <- Frame.encode(:response, envelope),
         true <- bytes <= Policy.limits(policy).response_bytes do
      {:ok, bytes}
    else
      _ -> {:error, :store_unavailable}
    end
  end

  @doc "Derive audit fields only from an already verified node or discovery response."
  @spec summary(map()) :: map()
  def summary(envelope) do
    gaps =
      for %{"code" => code} <- envelope["coverage"]["gaps"] do
        Enum.find(@codes, &(Atom.to_string(&1) == code)) || :incomplete
      end

    fields = %{gap_codes: Enum.uniq(gaps)}

    if envelope["operation"] == "observation",
      do: Map.put(fields, :observation_id, envelope["data"]["observation_id"]),
      else: fields
  end
end
