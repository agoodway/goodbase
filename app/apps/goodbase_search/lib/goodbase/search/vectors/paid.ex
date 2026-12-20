defmodule GoodBase.Search.Vectors.Paid do
  @moduledoc "Routes explicitly priced requests through a durable execution, never through Torus."
  import GoodBase.Search.Indexing.Store, only: [query!: 2]
  alias GoodBase.Search.Indexing.Target
  alias GoodBase.Search.Passages
  alias GoodBase.Search.Vectors.{Authority, Manifest, Model, SpendAdapter}
  alias GoodBase.Spending
  alias GoodBase.Spending.Access, as: SpendingAccess
  alias GoodBase.Spending.{Coverage, Gate, Operation}

  @denied {:error, :spending_denied}

  @doc "Requires paid storage only when a metered model is configured."
  def installed? do
    not Enum.any?(Model.configured(), fn {_, opts} -> match?({:spending, _}, opts[:billing]) end) or
      query!(
        "SELECT to_regclass('paid_embedding_batches') IS NOT NULL AND to_regclass('paid_embedding_items') IS NOT NULL AND to_regclass('paid_embedding_cooldowns') IS NOT NULL",
        []
      ).rows == [[true]]
  end

  @doc "Embeds one authorized question, binding retries to the caller."
  def query(m, scope, text, retry_key, inputs) do
    with {:ok, vectors, _fresh} <- query_scoped(m, scope, text, retry_key, inputs),
         do: {:ok, vectors}
  end

  @doc "Returns the scope checked after IO for ranking and hydration."
  def query_scoped(%{billing: {:spending, _}} = m, scope, text, retry_key, inputs) do
    owner = get_in(scope, [Access.key(:account), Access.key(:id)])

    with {:ok, attrs} <- principal(m, scope, owner),
         {:ok, b} <- invocation(m, attrs, owner, "query", [text], retry_key),
         true <- allowed?(scope, inputs, [text]),
         {:ok, vectors} <- execute(b, [text], scope, inputs),
         {:ok, fresh} <- visible_scope(b, scope),
         true <- allowed?(fresh, inputs, [text]) and Manifest.current?(b),
         true <- Manifest.finish(b, "complete") do
      {:ok, vectors, fresh}
    else
      _ -> @denied
    end
  end

  def query_scoped(m, scope, text, _, _) do
    owner = get_in(scope, [Access.key(:account), Access.key(:id)])

    if blocked?(m, owner) do
      @denied
    else
      with {:ok, vectors} <- Model.generate(m, [text], :query), do: {:ok, vectors, scope}
    end
  end

  defp visible_scope(%{user_id: nil} = b, scope) do
    with {:ok, _} <- Authority.scope(b), do: {:ok, scope}
  end

  defp visible_scope(_, scope), do: SpendingAccess.member(scope, "search:query", &{:ok, &1})

  @doc "Checks current target access and the exact seed before dispatch or reuse."
  def allowed?(scope, inputs, texts) do
    Enum.all?(inputs, fn {t, input} ->
      target = %{t | excluded_source_id: nil}

      target == Target.new(t.module) and permitted?(scope, target) and
        seed_matches?(scope, {target, input}, t.excluded_source_id, texts)
    end)
  end

  defp permitted?(scope, %{kind: :collection} = target), do: target.module.authorized?(scope)
  defp permitted?(scope, target), do: target.module.available?(scope, :retrieve)

  defp seed_matches?(_, _, nil, _), do: true

  defp seed_matches?(scope, {target, _} = input, id, [text]) do
    (target.kind == :collection or target.module.available?(scope, :similar)) and
      Passages.seed(scope, [input], id) == {:ok, text, id}
  end

  @doc "Rejects unclassified legacy providers after account cutover."
  def blocked?(%{billing: nil} = m, owner),
    do: Coverage.required?(owner || Model.configured()[m.id][:sponsor])

  def blocked?(_, _), do: false

  defp principal(m, _, nil), do: Authority.grant(m, nil)
  defp principal(_, %{user: %{id: user}}, owner), do: {:ok, %{user_id: user, account_id: owner}}
  defp principal(_, _, _), do: @denied

  @doc "Creates a new sponsored verification attempt for each explicit switch."
  def probe(%{billing: {:spending, _}} = m) do
    texts = ["configuration check"]

    with {:ok, attrs} <- Authority.grant(m, nil),
         {:ok, b} <- invocation(m, attrs, nil, "probe", texts, nil),
         {:ok, vectors} <- execute(b, texts, nil),
         true <- Manifest.finish(b, "complete") do
      {:ok, vectors}
    else
      _ -> @denied
    end
  end

  def probe(m),
    do:
      if(blocked?(m, nil), do: @denied, else: Model.generate(m, ["configuration check"], :query))

  defp invocation(m, attrs, owner, purpose, texts, key) do
    payer = attrs.account_id <> "/" <> (attrs[:user_id] || attrs.service_account_id)

    invocation =
      if key,
        do: Ecto.UUID.load!(binary_part(Manifest.digest(key), 0, 16)),
        else: Ecto.UUID.generate()

    create(m, attrs, owner, purpose, texts, payer, invocation)
  end

  @doc "Binds the immutable model, purpose and payer to an invocation."
  def create(m, attrs, owner, purpose, texts, payer, invocation) do
    {:spending, paths} = m.billing
    name = paths[if(attrs[:user_id], do: :interactive, else: :background)]

    fields =
      Map.merge(attrs, %{
        purpose: purpose,
        payer_key: payer,
        invocation_id: invocation,
        constraints: %{
          "owner" => owner,
          "operation" => name,
          "model" => m.id,
          "purpose" => purpose
        }
      })

    if is_binary(name), do: Manifest.create(m, fields, texts, name), else: @denied
  end

  @doc "Scopes lease checks to a single synchronous dispatch."
  def execute(b, texts, scope, inputs \\ []) do
    Process.put(
      {__MODULE__, b.id},
      {b.lease_token,
       fn fresh -> allowed?(if(b.user_id, do: fresh, else: scope), inputs, texts) end}
    )

    dispatch(b, texts, scope)
  after
    Process.delete({__MODULE__, b.id})
  end

  @doc "Checks the active lease and live target permissions."
  def authorized?(b, scope) do
    case Process.get({__MODULE__, b.id}) do
      {token, check} when token == b.lease_token -> check.(scope)
      _ -> false
    end
  end

  defp dispatch(b, texts, scope) do
    {permission, authority} =
      if b.user_id, do: {"search:query", nil}, else: {"search:paid_embed", Authority}

    with {:ok, op} <- Operation.normalize(b.operation, Gate.operation(b.operation)),
         %{adapter: SpendAdapter, category: "search", permission: ^permission} <- op,
         true <- op[:authority] == authority,
         {:ok, fresh} <- fresh(b, scope),
         {:ok, id} <- Spending.open(fresh, b.operation, b.id, authority),
         {1, _} <- Manifest.bind(b, id) do
      req = %{batch_id: b.id, model_id: b.model_id, inputs: texts}

      case Spending.call(fresh, id, "embed:0", req) do
        {:ok, {:ok, vectors}, _} ->
          {:ok, vectors}

        {:error, reason, info}
        when reason in [
               :paused,
               :stale,
               :execution_limit,
               :period_limit,
               :daily_limit,
               :unpriced,
               :unauthorized,
               :forbidden
             ] ->
          denial(%{b | execution_id: id}, info[:reset_at])

        _ ->
          {:error, :ambiguous}
      end
    else
      {:error, reason} when reason in [:paused, :unpriced, :unauthorized, :forbidden] ->
        denial(b, nil)

      _ ->
        @denied
    end
  end

  # A denial on a resumed lease cannot rule out a previous dispatch.
  defp denial(b, reset) do
    if Manifest.releasable?(b), do: {:denied, reset}, else: {:error, :ambiguous}
  end

  defp fresh(%{user_id: nil} = b, _), do: Authority.scope(b)
  defp fresh(_, scope), do: {:ok, scope}
end
