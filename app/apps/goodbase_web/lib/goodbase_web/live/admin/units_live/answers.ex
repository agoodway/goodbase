defmodule GoodBaseWeb.Admin.UnitsLive.Answers do
  @moduledoc """
  The units pages' answers to "is it tested?" and "is it working?", kept
  apart: the deployed commit's results, the state of production counts, and
  each unit's mark for both. Built from the shared pattern components.
  """
  use GoodBaseWeb, :html

  alias GoodBaseWeb.Admin.UnitsLive.Report

  @readme "apps/goodbase_observability/README.md"

  @doc "The deployed commit's results, said once at the top of a page."
  attr :id, :string, required: true
  attr :run, :any, required: true

  def results(%{run: {:ok, run}} = assigns) do
    assigns = assign(assigns, :run, run)

    ~H"""
    <p id={@id} class="font-mono text-xs text-muted">
      Tests: {if @run.partial, do: "partial run", else: "full run"} on commit {Report.short(
        @run.commit
      )} at {Report.timestamp(@run.run_at)}
    </p>
    <.notice :if={@run.partial} id={"#{@id}-partial"} kind="warning">
      <:title>Partial test run</:title>
      Commit {Report.short(@run.commit)} has only a partial run, so outcomes it didn't run show as not run, never as tested. Run the full test workflow on it.
    </.notice>
    """
  end

  def results(%{run: {:error, :no_revision}} = assigns) do
    ~H"""
    <.notice id={@id} kind="neutral">
      <:title>No deployed commit</:title>
      This app doesn't know which commit it runs, so it can't show test results. Deploys set it in <.tag>GOODBASE_DEPLOY_REVISION</.tag>.
    </.notice>
    """
  end

  def results(%{run: {:error, {:missing, commit}}} = assigns) do
    assigns = assign(assigns, :commit, Report.short(commit))

    ~H"""
    <.notice id={@id} kind="neutral">
      <:title>No test results for commit {@commit}</:title>
      It was deployed without them, so every outcome shows "No results" instead of a failure. Run the test workflow on {@commit}.
    </.notice>
    """
  end

  def results(%{run: {:error, {:invalid, commit}}} = assigns) do
    assigns = assign(assigns, :commit, Report.short(commit))

    ~H"""
    <.notice id={@id} kind="warning">
      <:title>Test results for commit {@commit} can't be read</:title>
      The release's
      <.tag>unit_results/</.tag>
      file for this commit isn't a results file, so every outcome shows "No results". Run the test workflow on {@commit} again.
    </.notice>
    """
  end

  @doc """
  Why a plugin's shipped results aren't used, when they aren't. `shipped`
  is what the run says about the plugin, nil when the tests ran without
  it. Says nothing without a run, which `results/1` covers, or when the
  results are used.
  """
  attr :id, :string, required: true
  attr :plugin, :string, required: true
  attr :run, :any, required: true
  attr :shipped, :map, default: nil

  attr :unit, :string,
    default: nil,
    doc: "the unit to suggest tagging; any of the plugin's if nil"

  def plugin_results(%{run: {:ok, _}, shipped: %{state: state}} = assigns)
      when state in [:matched, :in_umbrella],
      do: ~H""

  def plugin_results(%{run: {:ok, _}, shipped: %{state: :out_of_date}} = assigns) do
    ~H"""
    <.notice id={@id} kind="warning">
      <:title>{@plugin}'s test results are out of date</:title>
      The plugin's code changed after its tests ran, so its results aren't used. Install a version whose results match.
    </.notice>
    """
  end

  def plugin_results(%{run: {:ok, _}, shipped: %{state: :none}} = assigns) do
    ~H"""
    <.notice id={@id} kind="neutral">
      <:title>{@plugin} ships no test results</:title>
      To prove an outcome here, tag one of this product's tests with {if @unit,
        do: @unit,
        else: "one of its units"}.
    </.notice>
    """
  end

  def plugin_results(%{run: {:ok, _}, shipped: %{state: :invalid}} = assigns) do
    ~H"""
    <.notice id={@id} kind="warning">
      <:title>{@plugin}'s test results can't be read</:title>
      Its
      <.tag>priv/goodbase/unit_results.json</.tag>
      isn't a results file, or the tests couldn't find the plugin's installed code, so its results aren't used. Reinstall the plugin, then run the test workflow again.
    </.notice>
    """
  end

  def plugin_results(%{run: {:ok, _}, shipped: nil} = assigns) do
    ~H"""
    <.notice id={@id} kind="neutral">
      <:title>The test results don't mention {@plugin}</:title>
      The plugin wasn't installed when this commit's tests ran, so its results aren't here. Run the test workflow on this commit again.
    </.notice>
    """
  end

  def plugin_results(assigns), do: ~H""

  @doc "Why production counts are missing, when they are."
  attr :id, :string, required: true
  attr :counts, :any, required: true

  def counts_notice(%{counts: {:error, :not_configured}} = assigns) do
    assigns = assign(assigns, :readme, @readme)

    ~H"""
    <.notice id={@id} kind="neutral">
      <:title>Observability is off</:title>
      <p>
        Tests still show, but nothing counts calls in production. In development, run this from <.tag>app/</.tag>, then restart the server:
      </p>
      <.code_block
        id={"#{@id}-setup"}
        class="my-2"
        copy="mix goodbase.observability.setup"
        language="sh"
      >
        <:line>mix goodbase.observability.setup</:line>
      </.code_block>
      <p>
        For a release, follow "Turn it on in a release with a shared database" in <.tag>{@readme}</.tag>.
      </p>
    </.notice>
    """
  end

  def counts_notice(%{counts: {:error, :unavailable}} = assigns) do
    assigns = assign(assigns, :readme, @readme)

    ~H"""
    <.notice id={@id} kind="warning">
      <:title>Production counts are unavailable</:title>
      Observability didn't answer: its storage is unreachable or not set up yet, or another report held it for more than 2 seconds. Tests still show. Reload to try again, or see "Diagnose missing minutes" in <.tag>{@readme}</.tag>.
    </.notice>
    """
  end

  def counts_notice(assigns), do: ~H""

  @doc "A unit's test mark in the list."
  attr :id, :string, required: true
  attr :tested, :map, required: true

  def tested(assigns) do
    ~H"""
    <div id={@id} class="space-y-1">
      <%= case @tested.kind do %>
        <% :none -> %>
          <.status_badge>No results</.status_badge>
        <% :failed -> %>
          <.status_badge kind="error">{@tested.failed} failed</.status_badge>
        <% :gaps -> %>
          <.status_badge kind="error">{@tested.gaps} not tested</.status_badge>
        <% :partial -> %>
          <.status_badge>Partial run</.status_badge>
        <% :passed -> %>
          <.status_badge kind="primary">Tested</.status_badge>
        <% :plugin when @tested.by_plugin > 0 -> %>
          <.status_badge>Tested by plugin</.status_badge>
        <% kind when kind in [:plugin, :plugin_none] -> %>
          <.status_badge>No plugin results</.status_badge>
      <% end %>
      <p :if={@tested.kind not in [:none, :plugin_none]} class="text-xs text-muted">
        {@tested.tested} of {Report.outcomes(@tested.total)} passed
      </p>
    </div>
    """
  end

  @doc "A unit's production mark in the list."
  attr :id, :string, required: true
  attr :counts, :any, required: true
  attr :production, :map, default: nil
  attr :observed, :boolean, required: true
  attr :over_limit, :boolean, default: false

  def working(assigns) do
    ~H"""
    <div id={@id} class="space-y-1">
      <%= cond do %>
        <% @over_limit -> %>
          <.status_badge>Not recorded</.status_badge>
          <p class="text-xs text-muted">Over the limit</p>
        <% not @observed -> %>
          <.status_badge>Not observed</.status_badge>
        <% @counts == :loading -> %>
          <.skeleton class="h-4 w-24" />
          <span class="sr-only">Loading</span>
        <% @counts == {:error, :not_configured} -> %>
          <.status_badge>Off</.status_badge>
        <% is_nil(@production) -> %>
          <.status_badge>Unavailable</.status_badge>
        <% @production.state == :not_recorded -> %>
          <.status_badge>Not recorded</.status_badge>
        <% @production.faults > 0 -> %>
          <.status_badge kind="error">
            {Report.count(@production.faults, @production)} failures
          </.status_badge>
          <p class="text-xs text-muted">
            in {String.downcase(Report.count(@production.attempts, @production))} attempts
          </p>
        <% @production.coverage != :complete -> %>
          <.status_badge>Incomplete</.status_badge>
          <p class="text-xs text-muted">{incomplete(@production)}</p>
        <% @production.attempts == 0 -> %>
          <.status_badge>No calls</.status_badge>
        <% true -> %>
          <.status_badge kind="primary">No failures</.status_badge>
          <p class="text-xs text-muted">in {Report.number(@production.attempts)} attempts</p>
      <% end %>
    </div>
    """
  end

  @doc "What an incomplete window is missing."
  def incomplete(%{coverage: :unknown}), do: "Counts may be too high or too low"

  def incomplete(%{missing: 0}), do: "Some minutes were partly recorded"

  def incomplete(production),
    do: "#{production.missing} of #{production.settled} minutes missing"
end
