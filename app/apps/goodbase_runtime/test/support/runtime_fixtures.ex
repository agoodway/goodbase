defmodule GoodBase.Runtime.Fixtures do
  @moduledoc "Test-owned generations without application registration or local transport."

  alias GoodBase.Repo
  alias GoodBase.Runtime.Generation
  alias GoodBase.Runtime.Observation.Emitter.Context
  alias GoodBase.Runtime.Production.Access.Lease

  alias GoodBase.Runtime.Production.{
    Audit,
    Collector,
    EventBuffer,
    IncidentService,
    Links,
    Policy
  }

  alias GoodBase.Runtime.Production.EventBuffer.Admission
  alias GoodBase.Runtime.Production.Storage.PolicyPin

  @doc """
  Admits one event the way the production collector does: `Draft.project/5` builds it from a
  collector frame and `Admission.admit/5` stages it.

    * `binding` - from `EventBuffer.bind/2`. Its `:anchor_us` dates the event as the collector's
      handle does, so shifting it shifts the event's `at`.
    * `frame` - `%{root: "root_…", span: "sp_…", emitter: "em_…", seq: pos_integer()}`. A query's
      parent is the frame's span.
    * `input` - `{{source, target, event}, phase, duration_us, event_id}` for a callback, where
      `source` is `:live_view` or `:live_component`, `phase` is `:start`, `:stop` or `:exception`
      and a `nil` `event_id` mints one; or `{:query, measurements, metadata}` for a Repo query.
    * `opts` - `:active?` answers whether the breaker is still closed, always by default.
      `:detail` is the operation supplement, `nil` by default.
  """
  @spec record(EventBuffer.binding_handle(), map(), tuple(), keyword()) :: :ok | {:error, atom()}
  def record(%{token: {table, ref}, anchor_us: anchor}, frame, input, opts \\ []) do
    opts = Keyword.validate!(opts, active?: fn -> true end, detail: nil)

    case Admission.lookup(table, ref) do
      %{} = handle ->
        event = {:collector, frame, anchor, input}
        Admission.admit(handle, frame.root, event, {:closed, opts[:active?]}, opts[:detail])

      nil ->
        {:error, :unbound}
    end
  rescue
    ArgumentError -> {:error, :unbound}
  end

  @doc "Starts a fresh generation under the calling test's supervisor."
  @spec start_generation!(keyword()) :: pid()
  def start_generation!(slots \\ []) do
    slots =
      Keyword.validate!(slots, [
        :identity,
        :process_refs,
        :workers,
        :observation,
        :tracing,
        :history
      ])

    slots = Keyword.put_new(slots, :workers, [Task.Supervisor])
    spec = Supervisor.child_spec({Generation, slots}, id: make_ref())
    ExUnit.Callbacks.start_supervised!(spec)
  end

  @doc """
  Stores the pin of `policy`, then starts `Lease`, `EventBuffer`, `Links`, `IncidentService` and
  `Collector` under the calling test's supervisor, each with its module as child id.

  Options:

    * `:runtime_id` - the boot's runtime id, a fresh one by default
    * `:sources` - Lease and IncidentService sources, by default the stored pin and `Audit.ready/0`
    * `:grace_ms` - EventBuffer grace, `0` by default
    * `:sink` - when given, even as `nil`, starts `Links` with this sink and hands it to the service
    * `:links` - the links module handed to the service when `:sink` is absent, `nil` by default
    * `:release_id` - `"release"` by default
    * `:collector` - `false` leaves the Collector out
  """
  @spec start_production!(Policy.t(), keyword()) :: map()
  def start_production!(policy, opts \\ []) do
    opts =
      Keyword.validate!(opts, [
        :runtime_id,
        :sources,
        :sink,
        links: nil,
        grace_ms: 0,
        release_id: "release",
        collector: true
      ])

    pin = Policy.pin(policy)
    Repo.insert!(struct!(PolicyPin, pin))
    sources = opts[:sources] || %{pin: fn -> pin end, ledger_ready: &Audit.ready/0}
    common = [policy: policy, runtime_id: opts[:runtime_id] || Context.id("ri_")]
    lease = ExUnit.Callbacks.start_supervised!({Lease, policy: policy, sources: sources})

    buffer =
      ExUnit.Callbacks.start_supervised!(
        {EventBuffer, [grace_ms: opts[:grace_ms], lease: lease] ++ common}
      )

    links =
      if Keyword.has_key?(opts, :sink),
        do:
          ExUnit.Callbacks.start_supervised!(
            {Links, policy: policy, lease: lease, sink: opts[:sink]}
          )

    cursor_key = :crypto.strong_rand_bytes(32)

    service =
      ExUnit.Callbacks.start_supervised!(
        {IncidentService,
         common ++
           [
             buffer: buffer,
             lease: lease,
             links: if(links, do: Links, else: opts[:links]),
             release_id: opts[:release_id],
             cursor_key: cursor_key,
             sources: sources
           ]}
      )

    collector =
      if opts[:collector],
        do: ExUnit.Callbacks.start_supervised!({Collector, common ++ [buffer: buffer]})

    %{
      policy: policy,
      runtime_id: common[:runtime_id],
      pin: pin,
      sources: sources,
      cursor_key: cursor_key,
      lease: lease,
      buffer: buffer,
      links: links,
      service: service,
      collector: collector
    }
  end
end
