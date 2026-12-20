defmodule GoodBase.Hooks.RuleEngine do
  @moduledoc "Human-only, account-scoped management of versioned declarative hooks."
  import Ecto.Query, only: [from: 2]
  alias GoodBase.Accounts.Scope
  alias GoodBase.{Audit, Authorization, Hooks, Repo}
  alias GoodBase.Hooks.RuleEngine.{Adapter, Compiler, Preview, Rule, Store}
  alias GoodBase.Plugins.Activation
  @permission "hooks:manage_rules"

  @doc "Returns the trusted choice index for the published runtime."
  def index do
    case Hooks.runtime().rules do
      {Adapter, index} -> index
      _ -> %{}
    end
  end

  defdelegate conflict?(account, keys), to: Store

  @doc "Lists choice descriptors the current account member may configure."
  def catalog(scope) do
    with {:ok, current} <- manager(scope), do: {:ok, descriptors(visible(current))}
  end

  @doc "Loads the choice catalog and optional rule using the same current membership grants."
  def editor(scope, id) do
    with {:ok, current} <- manager(scope) do
      allowed = visible(current)

      case id && Store.get(current.account.id, id) do
        nil when is_nil(id) -> {:ok, descriptors(allowed), nil}
        nil -> {:error, :not_found}
        row -> {:ok, descriptors(allowed), view(allowed, row)}
      end
    end
  end

  defp descriptors(choices) do
    choices |> Map.values() |> Enum.map(&descriptor/1) |> Enum.sort_by(&{&1.hook, &1.key})
  end

  defp descriptor(%{handler: h} = c) do
    catalog = Hooks.runtime().catalog
    definition = Map.fetch!(catalog.definitions, h.key)

    %{
      owner: Map.get(c, :owner, :host),
      hook_kind: h.kind,
      writable: definition.writable,
      hook: h.key,
      hook_version: h.version,
      kind: Compiler.result(h.kind),
      mode: h.mode,
      key: h.id,
      provider: to_string(h.action_provider),
      version: h.action_version,
      fields: Map.new(c.fields, fn {k, s} -> {k, Map.drop(s, [:source, :default])} end),
      inputs:
        Map.new(c.inputs, fn {k, s} ->
          {k, if(s[:preview] == true, do: s, else: Map.delete(s, :default))}
        end)
    }
  end

  @doc "Lists all account rules, including restricted and uninstalled choices, in hook order."
  def list(scope) do
    with {:ok, scope} <- manager(scope) do
      allowed = visible(scope)
      account = scope.account.id

      rows = Store.account_rows(account)
      snapshot = Store.account_snapshot(account, rows, index())
      {:ok, Enum.map(rows, &view(allowed, &1, snapshot))}
    end
  end

  @doc "Lists the account’s rules for one hook in execution order, including disabled rules."
  def list(s, key) when is_binary(key) do
    with {:ok, s} <- manager(s) do
      index = visible(s)
      snapshot = Store.snapshot(s.account.id, key, index())
      {:ok, Enum.map(Store.rows(s.account.id, key), &view(index, &1, snapshot))}
    end
  end

  @doc "Summarizes enabled rules pinned to this plugin, including stale generations, without definitions."
  def affected(scope, plugin_id) do
    with {:ok, scope} <- manager(scope) do
      account = scope.account.id

      rows =
        Repo.all(
          from r in Rule,
            where:
              r.account_id == ^account and r.enabled and
                fragment("jsonb_exists(?, ?)", r.bindings, ^plugin_id),
            order_by: r.id,
            limit: 256
        )

      summarize_affected(scope, rows, index())
    end
  end

  defp summarize_affected(_, [], _), do: {:ok, []}

  defp summarize_affected(scope, rows, index) do
    permissions =
      for row <- rows,
          choice = index[{row.hook_key, row.definition["then"]["key"]}],
          permission <- choice.configure,
          uniq: true,
          do: permission

    if Enum.all?(permissions, &match?({:ok, _}, Authorization.authorize(scope, &1))) do
      snapshot = Store.account_snapshot(scope.account.id, rows, index)

      {:ok,
       for row <- rows do
         %{
           id: row.id,
           revision: row.revision,
           hook_key: row.hook_key,
           status: effective_status(row, index, snapshot)
         }
       end}
    else
      {:error, :unauthorized}
    end
  end

  defp effective_status(row, index, snapshot) do
    case Store.load(row, index, snapshot) do
      {:ok, _, _} -> :ready
      {:error, reason} when reason in [:stale_binding, :inactive, :incompatible] -> reason
      _ -> :unavailable
    end
  end

  @doc "Returns the current revision and status, omitting the document when access is restricted."
  def fetch(s, id) do
    with {:ok, s} <- manager(s) do
      case Store.get(s.account.id, id) do
        nil -> {:error, :not_found}
        r -> {:ok, view(visible(s), r)}
      end
    end
  end

  @doc "Checks the document and configuration permissions without saving a rule."
  def validate(s, doc) do
    with {:ok, s} <- manager(s), {:ok, p} <- compile(s, doc), do: {:ok, descriptor(p.choice)}
  end

  @doc "Simulates predicate matches on projected sample data without invoking callbacks."
  def preview(s, attrs, sample) do
    with {:ok, s} <- manager(s),
         {:ok, r} <- original(s, attrs),
         {:ok, p} <- compile(s, attrs.document) do
      Preview.run(r, p, sample, visible(s))
    end
  end

  defp original(s, %{id: id, revision: rev, document: _} = attrs) when map_size(attrs) == 3 do
    with {:ok, r} <- Store.fetch(s.account.id, id, rev, nil), :ok <- existing(s, r), do: {:ok, r}
  end

  defp original(s, %{document: _} = attrs) when map_size(attrs) == 1,
    do: {:ok, %Rule{account_id: s.account.id}}

  defp original(_, _), do: Compiler.invalid()

  @doc "Creates a disabled rule at revision one."
  def create(s, doc), do: write(s, :create, nil, nil, doc)

  @doc "Replaces the document if the supplied revision is current and active bindings still match."
  def replace(s, id, rev, doc), do: write(s, :replace, id, rev, doc)
  @doc "Pins current plugin generations on enable and releases the bindings on disable."
  def set_enabled(s, id, rev, true), do: write(s, :enable, id, rev, nil)
  def set_enabled(s, id, rev, false), do: write(s, :disable, id, rev, nil)
  @doc "Deletes a disabled rule at the expected revision."
  def delete(s, id, rev), do: write(s, :delete, id, rev, nil)

  defp write(s, op, id, rev, doc) do
    with {:ok, s} <- manager(s) do
      Authorization.permission_transaction(s, @permission, fn grants ->
        locked_write(Map.merge(s, grants), op, id, rev, doc)
      end)
    end
  rescue
    Ecto.ConstraintError -> {:error, :conflict}
  end

  defp locked_write(s, op, id, rev, doc) do
    a = s.account.id

    with {:ok, keys} <- reservations(a, op),
         {:ok, r} <- locked(a, id, rev, op),
         {:ok, next} <- change(s, r, op, doc, keys),
         {:ok, saved} <- persist(next, op) do
      Audit.log(s, "hook_rule." <> action(op), {"hook_rule", saved.id},
        metadata: %{
          "revision" => saved.revision,
          "hook" => saved.hook_key,
          "provider" => saved.definition["then"]["provider"]
        }
      )

      {:ok, view(visible(s), saved)}
    end
  end

  defp reservations(a, op) when op in [:disable, :delete, :create] do
    with :ok <- GoodBase.Plugins.Store.exclusive(a), do: {:ok, []}
  end

  defp reservations(a, _), do: Activation.reservations(a)
  defp locked(a, _, _, :create), do: {:ok, %Rule{account_id: a}}
  defp locked(a, id, rev, _), do: Store.fetch(a, id, rev, :write)
  defp change(_, r, :disable, _, _), do: {:ok, %{r | enabled: false, bindings: %{}}}
  defp change(_, %{enabled: true}, :delete, _, _), do: {:error, :conflict}
  defp change(_, r, :delete, _, _), do: {:ok, r}

  defp change(s, r, op, doc, keys) do
    with :ok <- existing(s, r),
         {:ok, plan} <- compile(s, if(op == :enable, do: r.definition, else: doc)),
         do: Store.candidate(r, plan, r.enabled or op == :enable, keys)
  end

  defp persist(r, :delete), do: Repo.delete(%{r | revision: r.revision + 1})
  defp persist(r, :create), do: Store.save(r)
  defp persist(r, _), do: Store.save(%{r | revision: r.revision + 1})
  defp action(:create), do: "created"
  defp action(:replace), do: "replaced"
  defp action(:enable), do: "enabled"
  defp action(:disable), do: "disabled"
  defp action(:delete), do: "deleted"

  defp view(allowed, r, snapshot \\ nil) do
    status =
      if r.enabled do
        case Store.load(r, index(), snapshot) do
          {:ok, _, _} -> :ready
          {:error, reason} -> reason
        end
      else
        :disabled
      end

    summary =
      Map.take(r, [:id, :revision, :hook_key, :hook_version, :enabled, :kind, :priority])
      |> Map.put(:status, status)

    if match?({:ok, _}, Compiler.compile(r.definition, allowed)),
      do: Map.put(summary, :definition, r.definition),
      else: summary
  end

  defp existing(_, %{id: nil}), do: :ok

  defp existing(s, r) do
    case compile(s, r.definition) do
      {:ok, _} -> :ok
      _ -> {:error, :unauthorized}
    end
  end

  defp compile(s, d) do
    with {:ok, plan} <- Compiler.compile(d, index()),
         :ok <- allowed(s, plan.choice),
         do: {:ok, plan}
  end

  defp visible(scope) do
    choices = index()
    permissions = for {_, c} <- choices, permission <- c.configure, uniq: true, do: permission
    allowed = Map.new(permissions, &{&1, Authorization.can?(scope, &1)})
    Map.filter(choices, fn {_, c} -> Enum.all?(c.configure, &Map.fetch!(allowed, &1)) end)
  end

  defp allowed(s, c) do
    if Enum.all?(c.configure, &match?({:ok, _}, Authorization.authorize(s, &1))),
      do: :ok,
      else: {:error, :unauthorized}
  end

  defp manager(
         %Scope{
           execution: nil,
           impersonator: nil,
           admin_api_key: nil,
           service_account: nil,
           account_user: %{id: id, account_id: a, user_id: u},
           user: %GoodBase.Accounts.User{id: u},
           account: %GoodBase.Accounts.Account{id: a}
         } = s
       ) do
    case Authorization.authorize(s, @permission) do
      {:ok, %{account_user: %{id: ^id}} = grants} -> {:ok, Map.merge(s, grants)}
      _ -> {:error, :unauthorized}
    end
  end

  defp manager(_), do: {:error, :unauthorized}
end
