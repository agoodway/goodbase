defmodule GoodBase.Runtime.Observation.Revision do
  @moduledoc """
  Opaque sealed evidence identity. CUT supplies a fresh random rev_ handle on
  first seal and whenever the binding changes. Keep the binding with the session.
  Never use a traversal token, scan position or live high watermark as the ID.

  A missing prefix is inclusive and conservative across all families, even if
  the evicted rows might belong to another root. Report it separately from
  admission gaps. A new partial read must use a fresh ID. Readers pin the same
  ID before, during and after reduction. Authorization and expiry precede lookup.
  """

  alias GoodBase.Runtime.Observation.{Cut, Schema}

  @enforce_keys [:id, :cut, :missing]
  defstruct @enforce_keys
  @type prefix :: nil | {pos_integer(), pos_integer()}
  @type t :: %__MODULE__{id: binary(), cut: Cut.t(), missing: prefix()}

  @doc "Binds an allocated revision to sealed metadata and the intersecting eviction watermark."
  @spec bind(Cut.t(), non_neg_integer(), binary()) ::
          {:ok, t()} | {:error, :observation_open | :invalid_revision}
  def bind(%Cut{state: :sealed, epoch: epoch, observation_id: obs} = cut, evicted, id)
      when is_integer(evicted) and evicted >= 0 do
    if sealed_bounds?(cut.bounds) and Schema.id?(cut.runtime_id, "ri_") and Schema.id?(id, "rev_") and
         Schema.id?(epoch, "ep_") and
         Schema.id?(obs, "obs_" <> binary_part(epoch, 3, 32) <> "_") do
      {:ok, %__MODULE__{id: id, cut: cut, missing: missing(cut.bounds, evicted)}}
    else
      {:error, :invalid_revision}
    end
  end

  def bind(%Cut{state: :sealed}, _, _), do: {:error, :invalid_revision}
  def bind(_, _, _), do: {:error, :observation_open}

  @doc "Checks the current authorized binding against a pinned reader and live eviction watermark."
  @spec check(t(), t(), non_neg_integer()) ::
          :ok | {:error, :recorder_restarted | :snapshot_changed}
  def check(%__MODULE__{cut: old} = pinned, %__MODULE__{cut: cut} = current, evicted) do
    cond do
      old.runtime_id != cut.runtime_id or old.epoch != cut.epoch ->
        {:error, :recorder_restarted}

      pinned != current or current.missing != missing(cut.bounds, evicted) ->
        {:error, :snapshot_changed}

      true ->
        :ok
    end
  end

  @doc "Returns the missing inclusive range for page replay or sealed evidence, clipped at F."
  @spec missing(Cut.bounds(), non_neg_integer()) :: prefix()
  def missing(%{after_seq: lower, through_seq: upper}, evicted) do
    last = min(upper, evicted)
    if last > lower, do: {lower + 1, last}
  end

  defp sealed_bounds?(b) do
    times = [b.open_us, b.close_us, b.seal_us]
    seqs = [b.after_seq, b.stop_seq, b.through_seq]

    Enum.all?(times ++ seqs, &(is_integer(&1) and &1 >= 0)) and
      times == Enum.sort(times) and seqs == Enum.sort(seqs) and
      (b.close_us != b.seal_us or b.stop_seq == b.through_seq)
  end
end
