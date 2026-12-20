defmodule GoodBaseWeb.Admin.AccountProfilesLive.Spending do
  @moduledoc false
  use GoodBaseWeb, :html
  alias GoodBase.AccountProfiles
  alias GoodBase.AccountProfiles.{Financial, Input, Query}
  alias GoodBase.Spending
  alias GoodBase.Spending.{Categories, Ledger, Money, Report}

  @doc "Load a single month and a page of receipts using the authenticated target."
  def load(scope, selection, page, admin, offset \\ 0) do
    target = target(selection)
    at = Ledger.now()
    first = Date.shift(Date.beginning_of_month(DateTime.to_date(at)), month: offset)
    params = %{from: first, to: Date.end_of_month(first), page: page, page_size: 15}

    with {:ok, summary} <- Report.summary(scope, target, params),
         {:ok, calls} <- Report.calls(scope, target, params),
         {:ok, usage} <- Report.usage_windows(scope, target, at) do
      rows = rows(scope, target, summary, admin, offset)
      policy = policy(scope, target)
      next_month = Date.add(Date.end_of_month(DateTime.to_date(at)), 1)
      reset = DateTime.new!(next_month, ~T[00:00:00], "Etc/UTC")
      deadlines = [reset, policy && policy.reset_at | Enum.map(rows, & &1.expiry)]

      %{
        refresh_at: deadlines |> Enum.reject(&is_nil/1) |> Enum.min(DateTime),
        summary: summary,
        calls: calls,
        usage: usage.items,
        page: page,
        first: first,
        offset: offset,
        reset: Date.add(params.to, 1),
        account: selection["account_id"],
        admin: admin,
        policy: policy,
        rows: rows
      }
    else
      _ -> nil
    end
  end

  @doc "Replace the panel timer whenever its month or applicable policy changes."
  def schedule(socket) do
    if timer = socket.assigns[:spending_timer], do: Process.cancel_timer(timer)

    timer =
      if Phoenix.LiveView.connected?(socket) && socket.assigns.spending do
        delay = DateTime.diff(socket.assigns.spending.refresh_at, Ledger.now(), :millisecond)
        :erlang.start_timer(max(delay + 1, 1), self(), :refresh_spending)
      end

    assign(socket, :spending_timer, timer)
  end

  @doc "Page within the selected month and reset pagination on month changes."
  def navigate(data, "spending-month", delta), do: {1, min(0, data.offset + delta)}
  def navigate(data, "spending-page", delta), do: {max(1, data.page + delta), data.offset}

  defp target(%{"account_id" => id}), do: {:account, id}
  defp target(%{"profile_id" => id}), do: {:profile, id}
  defp target(_), do: :installation
  defp policy(_, {:profile, _}), do: nil

  defp policy(scope, target) do
    key =
      case target do
        :installation -> "installation"
        {:account, id} -> "account/" <> id
      end

    case Spending.policy(scope, key) do
      {:ok, p} -> p
      _ -> nil
    end
  end

  defp rows(scope, target, summary, admin, offset) do
    grouped = Map.new(summary.by_category, &{&1.category, &1})
    categories = Enum.uniq(Categories.all() ++ Map.keys(grouped))
    totals = Map.put(grouped, :total, summary.totals)
    decisions = if offset == 0, do: decisions(scope, target, summary.as_of), else: %{}

    for slug <- [:total | categories] do
      amounts =
        Map.get(totals, slug, %{confirmed: 0, estimated: 0, held: 0, uncertain: 0, exposure: 0})

      decision = decisions[slug]
      limit = decision && decision.value

      balance =
        if match?({:account, _}, target) and limit != nil,
          do: Report.balance(limit, amounts.exposure)

      %{
        name: label(slug),
        amounts: amounts,
        limit: limit,
        balance: balance,
        expiry: decision && Map.get(decision, :next_transition),
        decision: if(admin, do: decision)
      }
    end
  end

  defp label(:total), do: "All providers"
  defp label(nil), do: "Unclassified"
  defp label(slug), do: String.capitalize(slug)
  defp key(:total), do: "spending.monthly.total"
  defp key(slug), do: "spending.monthly.category.#{slug}"

  defp decisions(_scope, {:account, id}, at) do
    Enum.reduce(Categories.all(), %{}, fn slug, acc ->
      case Financial.snapshot(id, slug, at) do
        {:ok, snapshot} -> Map.merge(acc, %{:total => snapshot.total, slug => snapshot.category})
        _ -> acc
      end
    end)
  end

  defp decisions(scope, target, _) do
    profile =
      case target do
        {:profile, id} -> id
        _ -> nil
      end

    for slug <- [:total | Categories.all()],
        {:ok, %{items: [decision]}} <- [
          AccountProfiles.query(scope, %Query{
            action: "inspect_sources",
            key: key(slug),
            profile_id: profile
          })
        ],
        into: %{},
        do: {slug, decision}
  end

  @doc "Bind financial changes to the server-selected target only."
  def command(target, %{"key" => key, "mode" => mode} = params) do
    with true <- key in Enum.map([:total | Categories.all()], &key/1),
         {:ok, value} <- amount(mode, params["amount"]),
         action <- action(target, mode, params["temporary"]) do
      target
      |> Map.merge(%{
        "key" => key,
        "value" => value,
        "reason" => params["reason"],
        "action" => action,
        "expires_at" => params["expiry"]
      })
      |> Map.reject(fn {_, v} -> v in [nil, ""] end)
      |> Input.command()
    else
      false -> {:error, :invalid_input}
      :error -> {:error, :invalid_amount}
    end
  end

  def command(_, _), do: {:error, :invalid_input}
  defp amount("inherit", _), do: {:ok, nil}
  defp amount("zero", _), do: {:ok, 0}
  defp amount("unlimited", _), do: {:ok, "unlimited"}
  defp amount("amount", s), do: Money.parse(s)
  defp amount(_, _), do: :error
  defp action(%{"account_id" => _}, "inherit", "temporary"), do: "cancel_temporary"
  defp action(%{"account_id" => _}, "inherit", _), do: "reset_override"
  defp action(%{"account_id" => _}, _, "temporary"), do: "set_temporary"
  defp action(%{"account_id" => _}, _, "replace"), do: "replace_temporary"
  defp action(%{"account_id" => _}, _, _), do: "set_permanent"
  defp action(_, "inherit", _), do: "reset_policy"
  defp action(_, _, _), do: "set_operation"

  @doc "Use only the revision and receipt identity originally displayed."
  def submit(scope, {:pause, p}, params),
    do: Spending.pause(scope, p.target, p.revision, !p.paused, params["reason"])

  def submit(scope, {:policy, p}, params) do
    with {:ok, n} <- Money.parse(params["amount"]),
         {calls, ""} when calls >= 0 <- Integer.parse(params["calls"] || "") do
      limits = Map.merge(p.limits, %{"money" => n, "calls" => calls})

      Spending.set_policy(scope, p.target, p.revision, limits, params["reason"],
        window: params["window"]
      )
    else
      _ -> {:error, :invalid}
    end
  end

  def submit(scope, {:resolve, row}, params) do
    case disposition(params) do
      :error ->
        {:error, :invalid}

      decision ->
        Spending.resolve(
          scope,
          row.id,
          row.revision,
          decision,
          params["evidence"],
          params["reason"]
        )
    end
  end

  defp disposition(%{"decision" => "unbilled"}), do: :unbilled
  defp disposition(%{"decision" => "estimate"}), do: :estimate

  defp disposition(%{"decision" => "confirmed", "units" => units}) when is_binary(units) do
    case Jason.decode(units) do
      {:ok, v} when is_map(v) -> {:confirmed, v}
      _ -> :error
    end
  end

  defp disposition(_), do: :error

  @doc "Format unlimited and exact decimal amounts."
  def usd(nil), do: "—"
  def usd("unlimited"), do: "Unlimited"
  def usd(n), do: Money.format(n)

  @doc "Shared financial summary for a selected scope."
  def panel_view(assigns) do
    ~H"""
    <.panel id="spending-summary" title="Monthly spending">
      <p>{@data.first} through {Date.add(@data.reset, -1)} · Resets {@data.reset} at 00:00 UTC</p>
      <p>Each account has its own limits. Charges follow the profile at reservation time.</p>
      <.notice kind="warning">
        Only metered providers are included. {@data.summary.coverage.unknown_count} calls lack historical profile data.
      </.notice>
      <div id="spending-coverage" class="break-words">
        <p :if={@data.summary.coverage.providers == []}>Coverage dates unknown for this period.</p>
        <p :for={provider <- @data.summary.coverage.providers}>
          {provider.provider} · {if provider.start,
            do: "Metered since #{provider.start}",
            else: "Coverage dates unknown"}
          <span :if={provider.gap}>· Incomplete coverage from {elem(provider.gap, 0)} through {elem(
            provider.gap,
            1
          )}</span>
        </p>
      </div>
      <.button_group>
        <.button id="spending-earlier" phx-click="spending-month" phx-value-step="-1">Earlier month</.button>
        <.button
          :if={@data.offset < 0}
          id="spending-later"
          phx-click="spending-month"
          phx-value-step="1"
        >Later month</.button>
      </.button_group>
      <.table id="spending-categories" rows={@data.rows}>
        <:col :let={r} label="Category">{r.name}</:col>
        <:col :let={r} label="Exposure">
          <div class="min-w-0 break-words text-right md:text-left">
            <p>{usd(r.amounts.exposure)}</p>
            <p>Confirmed {usd(r.amounts.confirmed)} · Estimated {usd(r.amounts.estimated)}</p>
            <p>Held {usd(r.amounts.held)} · Uncertain {usd(r.amounts.uncertain)}</p>
          </div>
        </:col>
        <:col :let={r} :if={@data.offset == 0} label="Monthly limit per account">
          <div class="min-w-0 break-words text-right md:text-left">
            {usd(r.limit)}
            <span :if={r.decision}>{r.decision.source}</span>
            <.status_badge :if={r.decision && r.decision.locked}>Locked</.status_badge>
            <p :if={r.decision && Map.get(r.decision, :next_transition)}>
              Expires {r.decision.next_transition}
            </p>
          </div>
        </:col>
        <:col :let={r} :if={@data.account && @data.offset == 0} label="Remaining">
          <div class="min-w-0 break-words text-right md:text-left">
            {if r.balance, do: usd(r.balance.remaining), else: "Unavailable"}
            <p :if={r.balance && r.balance.overage > 0}>Over by {usd(r.balance.overage)}</p>
          </div>
        </:col>
      </.table>
      <p>
        Independent provider, account and installation controls or pauses may stop a request earlier.
      </p>
      <div :if={@data.policy} class="space-y-2">
        <.status_badge>{status(@data.policy)}</.status_badge>
        <p :if={@data.policy.window}>
          {@data.policy.window} control · {usd(@data.policy.used["money"] || 0)} used of {usd(
            @data.policy.limits["money"]
          )} · {@data.policy.limits["calls"]} calls allowed
        </p>
        <.button
          :if={@data.admin}
          id="spending-pause"
          phx-click="spending-dialog"
          phx-value-mode="pause"
        >{pause_title(@data.policy)}</.button>
        <.button
          :if={@data.admin}
          id="spending-edit-policy"
          phx-click="spending-dialog"
          phx-value-mode="policy"
        >Edit independent control</.button>
      </div>
    </.panel>
    <.monthly :if={@data.admin && @data.offset == 0} data={@data} />
    <.panel id="provider-calls" title="Provider calls">
      <.table id="spending-receipts" rows={@data.calls.items} empty={@data.calls.items == []}>
        <:col :let={r} label="Day">{r.period}</:col>
        <:col :let={r} label="Category">{label(r.category)} · {r.operation}</:col>
        <:col :let={r} label="State">{r.state} · {usd(r.units["money"] || 0)}</:col>
        <:col :let={r} :if={@data.admin} label="Receipt">
          <div class="break-all">
            <p>{r.provider} · {r.sku} · {r.id} · Revision {r.revision}</p>
            <p>
              Account {r.account_id} · Profile {r.profile_id ||
                if(r.legacy, do: "Unknown", else: "None")}
            </p>
            <p>Prior {Jason.encode!(r.prior_units)} · Revised {Jason.encode!(r.revised_units)}</p>
            <p :if={r.evidence}>Evidence {r.evidence}</p>
            <.button
              :if={r.state in ["uncertain", "estimated"]}
              phx-click="spending-dialog"
              id={"spending-resolve-#{r.id}"}
              phx-value-mode="resolve"
              phx-value-id={r.id}
              aria-label={"Resolve receipt #{r.id}"}
            >Resolve receipt</.button>
          </div>
        </:col>
        <:empty_state>No provider calls in this period.</:empty_state>
      </.table>
      <.button
        :if={@data.page > 1}
        id="spending-previous-page"
        phx-click="spending-page"
        phx-value-step="-1"
      >Previous calls</.button>
      <.button
        :if={@data.calls.next_page}
        id="spending-next-page"
        phx-click="spending-page"
        phx-value-step="1"
      >Next calls</.button>
    </.panel>
    <.panel :if={@data.admin} id="current-usage" title="Current usage by current assignment">
      <.table id="spending-usage" rows={@data.usage} empty={@data.usage == []}>
        <:col :let={r} label="Meter">{r.key}</:col>
        <:col :let={r} label="Profile">{r.profile_id || "None"}</:col>
        <:col :let={r} label="Used">{r.current} · {r.reserved} reserved</:col>
        <:col :let={r} label="Reset">{r.reset_at || "No reset"}</:col>
        <:empty_state>No current usage windows.</:empty_state>
      </.table>
    </.panel>
    """
  end

  defp status(%{paused: true}), do: "Paused"
  defp status(%{limits: limits}) when map_size(limits) == 0, do: "Unconfigured · requests blocked"
  defp status(_), do: "Active"
  defp pause_title(%{paused: true}), do: "Resume spending"
  defp pause_title(_), do: "Pause spending"

  defp monthly(assigns) do
    assigns = assign(assigns, form: to_form(%{}, as: :monthly))

    ~H"""
    <.panel title="Monthly policy">
      <.form for={@form} id="monthly-policy" phx-submit="monthly-preview">
        <div class="grid gap-3 sm:grid-cols-2">
          <.input
            field={@form[:key]}
            type="select"
            label="Ceiling"
            options={Enum.map([:total | Categories.all()], &{label(&1), key(&1)})}
          />
          <.input
            field={@form[:mode]}
            type="select"
            label="Policy"
            options={[
              {"Amount", "amount"},
              {"Stop all calls", "zero"},
              {"Unlimited", "unlimited"},
              {"Inherit", "inherit"}
            ]}
          />
          <.input field={@form[:amount]} label="USD" hint="Up to nine decimal places." />
          <.input field={@form[:reason]} label="Reason" required />
          <.input
            :if={@data.account}
            field={@form[:temporary]}
            type="select"
            label="Duration"
            options={[
              {"Permanent", "permanent"},
              {"Temporary", "temporary"},
              {"Replace temporary", "replace"}
            ]}
          />
          <.input
            :if={@data.account}
            field={@form[:expiry]}
            label="Temporary expiry with time zone"
            placeholder="2030-01-01T00:00:00Z"
          />
        </div>
        <.form_actions>
          <.button type="submit" id="monthly-submit" phx-disable-with="Preparing preview…">Preview monthly policy</.button>
        </.form_actions>
      </.form>
    </.panel>
    """
  end

  defp title({:pause, p}), do: pause_title(p)
  defp title({:policy, _}), do: "Edit independent control"
  defp title({:resolve, _}), do: "Resolve receipt"

  @doc "Collect an audited change tied to the selected control or receipt revision."
  def dialog(assigns) do
    assigns = assign(assigns, form: to_form(%{}, as: :control))

    ~H"""
    <.editor_dialog id="spending-dialog" title={title(@dialog)} on_cancel="spending-close">
      <.form for={@form} id="control-change" phx-submit="spending-submit">
        <p>Revision {elem(@dialog, 1).revision}</p>
        <div :if={elem(@dialog, 0) == :resolve}>
          <p class="break-all">Receipt {elem(@dialog, 1).id}</p>
          <.input
            field={@form[:decision]}
            type="select"
            label="Disposition"
            options={[
              {"Confirmed", "confirmed"},
              {"Unbilled", "unbilled"},
              {"Estimate at maximum", "estimate"}
            ]}
          />
          <.input field={@form[:units]} label="Confirmed units as JSON" />
          <.input field={@form[:evidence]} label="Provider evidence ID" required />
        </div>
        <div :if={elem(@dialog, 0) == :policy}>
          <.input field={@form[:amount]} label="Maximum USD" required />
          <.input field={@form[:calls]} type="number" min="0" label="Maximum calls" required />
          <.input
            field={@form[:window]}
            type="select"
            label="Window"
            options={~w(daily weekly monthly)}
            value={elem(@dialog, 1).window}
          />
          <.notice kind="warning">
            Changing the window restarts this control. Monthly profile exposure is unchanged.
          </.notice>
        </div>
        <.input
          field={@form[:reason]}
          label="Reason code"
          hint="Use letters, digits, dots, dashes, colons or underscores."
          required
        />
        <.dialog_actions>
          <.button id="spending-cancel" type="button" variant="ghost" phx-click="spending-close">Cancel</.button>
          <.button id="spending-submit" type="submit" variant="primary" phx-disable-with="Saving…">{title(
            @dialog
          )}</.button>
        </.dialog_actions>
      </.form>
    </.editor_dialog>
    """
  end
end
