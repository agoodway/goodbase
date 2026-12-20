defmodule GoodBase.DataMigration.Definition do
  @moduledoc "Immutable compiled migration metadata and checkpoint validation."
  @enforce_keys [:owner, :version, :module]
  defstruct [
    :owner,
    :version,
    :module,
    :checksum,
    :desired_digest,
    :delivery,
    phase: :background,
    policy: :once,
    trigger: :automatic,
    mode: :database,
    dependencies: [],
    batch_size: 500,
    attempt_limit: 5
  ]

  @type t :: %__MODULE__{}
  @phases [:pre_deploy, :post_deploy, :background, :cleanup]

  @doc "Returns the rollout order of a phase."
  @spec rank(atom()) :: non_neg_integer()
  def rank(phase),
    do: Enum.find_index(@phases, &(&1 == phase)) || raise(ArgumentError, "invalid phase")

  @doc false
  def build!(module, file, opts) do
    opts =
      Keyword.validate!(opts, [
        :owner,
        :version,
        :phase,
        :policy,
        :trigger,
        :mode,
        :dependencies,
        :batch_size,
        :attempt_limit,
        :delivery,
        :helpers
      ])

    {helpers, opts} = Keyword.pop(opts, :helpers, [])
    definition = struct!(__MODULE__, Keyword.put(opts, :module, module))
    validate_fields!(definition)
    definition = %{definition | dependencies: Enum.sort(definition.dependencies)}

    inputs =
      Enum.map(helpers, fn path -> path |> Path.expand(Path.dirname(file)) |> normalized() end)

    checksum = digest({Map.from_struct(definition), source_without_use_options(file), inputs})
    %{definition | checksum: checksum}
  end

  defp source_without_use_options(file) do
    file
    |> normalized()
    |> Code.string_to_quoted!()
    |> Macro.prewalk(fn
      {:use, meta, [{:__aliases__, _, [:GoodBase, :DataMigration]} = name, _]} ->
        {:use, meta, [name]}

      node ->
        node
    end)
    |> Macro.to_string()
  end

  defp normalized(file), do: file |> File.read!() |> String.replace("\r\n", "\n")

  @doc "Computes a lowercase SHA-256 over deterministic Erlang terms with ordered map keys."
  @spec digest(term()) :: String.t()
  def digest(value) do
    :crypto.hash(:sha256, :erlang.term_to_binary(value, [:deterministic]))
    |> Base.encode16(case: :lower)
  end

  defp validate_fields!(d) do
    rank(d.phase)

    unless valid_id?({d.owner, d.version}) and d.policy in [:once, :per_release, :on_change] and
             d.trigger in [:automatic, :manual] and d.mode in [:database, :reconcile, :external] and
             d.batch_size in 1..100_000 and d.attempt_limit in 1..1000 and
             valid_dependencies?(d.dependencies) do
      raise ArgumentError, "invalid migration definition"
    end
  end

  defp valid_dependencies?(deps),
    do: is_list(deps) and Enum.all?(deps, &valid_id?/1) and Enum.uniq(deps) == deps

  defp valid_id?({owner, v}),
    do:
      is_binary(owner) and String.valid?(owner) and String.trim(owner) != "" and is_integer(v) and
        v > 0

  defp valid_id?(_), do: false

  @doc "Rejects unsupported delivery guarantees and missing mode-specific callbacks."
  @spec validate!(t()) :: :ok
  def validate!(d) do
    validate_fields!(d)

    unless is_binary(d.checksum) and d.checksum =~ ~r/\A[a-f0-9]{64}\z/,
      do: raise(ArgumentError, "invalid migration checksum")

    callbacks =
      case d.mode do
        :external ->
          unless d.delivery in [:lookup, :idempotent],
            do: raise(ArgumentError, "unsafe external delivery")

          [prepare_effect: 2, send_effect: 2, lookup_effect: 2, confirmed_checkpoint: 2]

        _ ->
          [run_batch: 3]
      end

    for {name, arity} <- callbacks do
      unless function_exported?(d.module, name, arity),
        do: raise(ArgumentError, "missing migration callback #{name}/#{arity}")
    end

    :ok
  end

  @doc "Checks progress, JSON fidelity and row limits before a batch commits."
  @spec validate_batch!(term(), term(), pos_integer()) :: term()
  def validate_batch!(result, previous, limit) do
    valid =
      case result do
        {:continue, next, count} ->
          advances?(next, previous) and json?(next) and count in 0..limit

        {:done, count} ->
          count in 0..limit

        {kind, code} when kind in [:error, :retry] ->
          valid_code?(code)

        _ ->
          false
      end

    unless valid and limit in 1..100_000, do: raise(ArgumentError, "invalid migration batch")
    result
  end

  defp valid_code?(code), do: is_atom(code) or is_binary(code)

  defp advances?(nil, _), do: false
  defp advances?(next, previous) when is_number(next) and is_number(previous), do: next > previous
  defp advances?(next, previous), do: next != previous

  defp json?(value) when is_binary(value), do: String.valid?(value)
  defp json?(value) when is_list(value), do: Enum.all?(value, &json?/1)

  defp json?(value) when is_map(value) and not is_struct(value),
    do: Enum.all?(value, fn {k, v} -> is_binary(k) and String.valid?(k) and json?(v) end)

  defp json?(value), do: is_number(value) or is_boolean(value) or is_nil(value)
end
