defmodule GoodBase.Runtime.Diagnostics.Equality do
  @moduledoc """
  Optional local SELECT equality. The generation owner creates one policy for
  the epoch and discards it on reset. Only the private Event field receives
  capture keys. A trusted reader supplies its authorized cut and read grant.
  """

  alias GoodBase.Runtime.Observation.{Cut, Event, Schema}
  alias GoodBase.Runtime.Observation.Repo.Statement

  @derive {Inspect, only: [:epoch]}
  @enforce_keys [:epoch, :secret]
  defstruct @enforce_keys

  @opaque t :: %__MODULE__{epoch: binary(), secret: <<_::256>>}
  @type policy :: :disabled | t()

  @doc "Explicitly opts a local recorder epoch into keyed grouping."
  @spec enable_local(binary()) :: policy()
  def enable_local(epoch) do
    if Schema.id?(epoch, "ep_") do
      %__MODULE__{epoch: :binary.copy(epoch), secret: :crypto.strong_rand_bytes(32)}
    else
      :disabled
    end
  end

  @doc "Classifies once and seals exact SELECT bytes only for the opted-in projector."
  @spec project(policy(), module(), term()) :: {binary(), Event.equality()}
  def project(policy, repo, sql) do
    operation = Statement.operation(sql)
    {operation, capture(policy, operation, repo, sql)}
  end

  defp capture(%__MODULE__{secret: <<key::binary-size(32)>>}, "SELECT", repo, sql) do
    {:epoch_hmac, mac(key, ["gb.runtime.query.v1", Atom.to_string(repo), sql])}
  catch
    _, _ -> :disabled
  end

  defp capture(_, _, _, _), do: :disabled

  @doc "Returns a label only for an authorized member of a sealed observation."
  @spec fingerprint(policy(), Cut.t(), Event.t(), :allowed | :denied) :: binary() | nil
  def fingerprint(
        %__MODULE__{epoch: "ep_" <> hex = epoch, secret: secret},
        %Cut{epoch: epoch, state: :sealed, observation_id: obs} = cut,
        %Event{equality: <<digest::binary-size(32)>>} = row,
        :allowed
      ) do
    with true <- Schema.id?(obs, "obs_" <> hex <> "_"),
         true <- :equality in cut.coverage.enabled,
         false <- :equality in cut.coverage.disabled,
         {:ok, %{"kind" => "db.query", "attrs" => %{"operation" => "SELECT", "result" => "ok"}}} <-
           Cut.project(cut, row) do
      <<label::binary-size(16), _::binary>> = mac(secret, ["gb.runtime.group.v1", obs, digest])
      "q_" <> Base.encode16(label, case: :lower)
    else
      _ -> nil
    end
  end

  def fingerprint(_, _, _, _), do: nil

  defp mac(key, fields) do
    data = Enum.map(fields, fn field -> [<<byte_size(field)::32>>, field] end)
    :crypto.mac(:hmac, :sha256, key, data)
  end
end
