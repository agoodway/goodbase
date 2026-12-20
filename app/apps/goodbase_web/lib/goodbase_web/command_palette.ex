defmodule GoodBaseWeb.CommandPalette do
  @moduledoc """
  Runtime registry, provider runner, filtering, grouping, and action execution
  for the ⌘K command palette.

  User apps configure providers under `:goodbase_web, :command_palette`:

      config :goodbase_web, :command_palette, providers: [MyAppWeb.Palette]

  See `GoodBaseWeb.CommandPalette.Provider` for the provider contract.
  """

  @behaviour GoodBase.Hooks.Source
  @behaviour GoodBase.Hooks.Callback

  require Logger

  alias GoodBase.Hooks
  alias GoodBaseWeb.CommandPalette.{Builtin, Command, Context}

  defmodule Named do
    @moduledoc false
    @behaviour GoodBase.Hooks.Callback

    @impl true
    defdelegate call(invocation, data), to: GoodBaseWeb.CommandPalette
  end

  @providers_key "command_palette.providers"
  @task_supervisor GoodBaseWeb.CommandPalette.TaskSupervisor
  @default_read_timeout 3_000
  @default_max_per_group 8
  @min_search_length 2
  @generic_action_error "Something went wrong. Please try again."

  @type entry :: %{
          key: String.t(),
          provider_index: non_neg_integer(),
          command: Command.t()
        }

  @type search_handle :: %{
          provider: module(),
          index: non_neg_integer(),
          pid: pid(),
          ref: reference(),
          timer: reference()
        }

  @doc "Whether to mount the palette and show its triggers."
  @spec enabled?() :: boolean()
  def enabled?, do: option(:enabled, true) != false

  defp option(key, default) do
    config = Application.get_env(:goodbase_web, :command_palette, [])
    if Keyword.keyword?(config), do: Keyword.get(config, key, default), else: default
  end

  @doc """
  Returns the ordered list of configured command palette provider modules.

  `GoodBaseWeb.CommandPalette.Builtin` is always first unless `builtin: false`
  is set under `config :goodbase_web, :command_palette`. Invalid provider
  entries are logged and skipped. Named hook contributions keep their
  original extra slot. Other contributions follow configured providers.
  """
  @spec providers() :: [module()]
  def providers do
    case configured_providers() do
      :disabled -> []
      legacy -> append_contributions(legacy)
    end
  end

  defp configured_providers do
    config = Application.get_env(:goodbase_web, :command_palette, [])
    opts = if Keyword.keyword?(config), do: config, else: []

    builtin = if Keyword.get(opts, :builtin, true) == false, do: [], else: [Builtin]
    configured = opts |> Keyword.get(:providers, []) |> sanitize_providers()

    extras = GoodBaseWeb.PluginProviders.slots()

    if enabled?(),
      do: Enum.uniq(builtin ++ sanitize_providers(extras, :extras) ++ configured),
      else: :disabled
  end

  @impl true
  @spec hooks() :: [Hooks.Definition.t()]
  def hooks do
    [
      %Hooks.Definition{
        key: @providers_key,
        kind: :contribute,
        version: 1,
        scope: :installation,
        input: %{},
        output: %{"provider_id" => :string}
      }
    ]
  end

  @doc """
  Registers the declaring `GoodBase.Hooks.Provider` as a palette provider.
  Return `CommandPalette.provider_handler(__MODULE__, "orders.search")`
  from its `handlers/0` instead of listing the module in palette config.
  Only the ID crosses the hook boundary. Provider reads still run in
  supervised tasks with the current palette context.

  A bridge that wraps legacy reads must declare them with `legacy:` and
  delegate `call/2` to this module. Each bridge then has its own callback
  identity for the hook catalog's overlap checks.
  """
  @spec provider_handler(module(), String.t(), keyword()) :: Hooks.Handler.t()
  def provider_handler(provider, id, opts \\ []) do
    legacy = Keyword.get(opts, :legacy, [])

    %Hooks.Handler{
      key: @providers_key,
      kind: :contribute,
      version: 1,
      id: id,
      priority: Keyword.get(opts, :priority, 100),
      legacy: legacy,
      callback: adapter(provider, legacy)
    }
  end

  defp adapter(_provider, []), do: __MODULE__
  defp adapter(provider, _legacy), do: provider

  @doc """
  Contributes at the matching `{:hook, id}` entry in `:extra_command_palette_providers`.
  Replacing the named entry with `false` or another provider removes the contribution.
  """
  @spec named_provider_handler(module(), String.t()) :: Hooks.Handler.t()
  def named_provider_handler(provider, id),
    do: %{provider_handler(provider, id) | callback: Named}

  @impl true
  @spec call(Hooks.Invocation.t(), map()) :: {:ok, [map()]}
  def call(%Hooks.Invocation{key: @providers_key, handler_id: id}, %{}),
    do: {:ok, [%{"provider_id" => id}]}

  @doc "Validates palette registrations at web startup without running provider reads."
  @spec validate!() :: :ok
  def validate! do
    with [_ | _] = handlers <- palette_handlers(Hooks.runtime()),
         legacy when is_list(legacy) <- configured_providers() do
      ordered_providers!(handlers, legacy)
    end

    :ok
  end

  defp palette_handlers(rt) do
    if Map.has_key?(rt.catalog.sources, __MODULE__) do
      Map.get(rt.catalog.handlers, @providers_key, [])
    end
  end

  defp append_contributions(legacy) do
    rt = Hooks.runtime()

    case palette_handlers(rt) do
      nil -> resolve_slots(legacy, [])
      handlers -> contribute(rt, handlers, legacy)
    end
  end

  defp contribute(rt, handlers, legacy) do
    providers = ordered_providers!(handlers, legacy)
    expected = Enum.map(handlers, &%{"provider_id" => &1.id})

    case Hooks.Dispatcher.contribute(rt, Hooks.Context.installation!(nil), @providers_key, %{}) do
      {:ok, ^expected} ->
        providers

      {:ok, _unexpected} ->
        Logger.warning("command_palette: unexpected provider IDs")
        resolve_slots(legacy, [])

      {:error, error} ->
        Logger.warning("command_palette: provider contribution failed (#{error.code})")
        resolve_slots(legacy, [])
    end
  end

  defp resolve_slots(legacy, named) do
    modules = Map.new(named, &{&1.id, &1.provider})

    Enum.flat_map(legacy, fn
      {:hook, id} -> List.wrap(modules[id])
      mod -> [mod]
    end)
  end

  defp ordered_providers!(handlers, legacy) do
    {named, appended} = Enum.split_with(handlers, &(&1.callback == Named and &1.legacy == []))
    slots = resolve_slots(legacy, named) |> Enum.uniq()

    Enum.each(appended, fn handler ->
      unless handler.callback == adapter(handler.provider, handler.legacy) do
        raise ArgumentError,
              "#{@providers_key} #{inspect(handler.provider)} #{handler.id} must use provider_handler/3"
      end

      for {mod, slot} <- Enum.with_index(slots),
          handler.provider == mod or handler.id == "#{@providers_key}.slot_#{slot}" or
            {mod, :commands} in handler.legacy or {mod, :search} in handler.legacy do
        raise ArgumentError,
              "#{@providers_key} #{inspect(handler.provider)} #{handler.id} overlaps palette slot #{slot} #{inspect(mod)}"
      end
    end)

    Enum.uniq(slots ++ Enum.map(appended, & &1.provider))
  end

  @doc """
  Calls `commands/1` across all providers that export it, concurrently, with a
  read timeout (default 3 seconds).

  Providers that raise, exit, time out, or return anything other than a list of
  well-formed `%Command{}` structs are logged and contribute nothing.
  """
  @spec load_commands(Context.t(), keyword()) :: [entry()]
  def load_commands(%Context{} = context, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, read_timeout())

    indexed =
      providers()
      |> Enum.with_index()
      |> Enum.filter(fn {mod, _index} -> exports?(mod, :commands, 1) end)

    tasks = Enum.map(indexed, fn {mod, index} -> start_command_task(mod, index, context) end)

    tasks
    |> Enum.map(&elem(&1, 0))
    |> Task.yield_many(timeout)
    |> Enum.zip(tasks)
    |> Enum.flat_map(fn {{task, result}, {_task, mod, index}} ->
      collect_command_result(task, result, mod, index)
    end)
  end

  defp start_command_task(mod, index, context) do
    task =
      Task.Supervisor.async_nolink(@task_supervisor, fn ->
        run_provider_read(mod, :commands, fn -> mod.commands(context) end)
      end)

    {task, mod, index}
  end

  @doc """
  Filters command entries case-insensitively. Every whitespace-separated word
  in the trimmed query must match `title` or at least one entry in `keywords`.
  """
  @spec filter_commands([entry()], String.t()) :: [entry()]
  def filter_commands(entries, query) when is_list(entries) and is_binary(query) do
    words =
      query
      |> String.trim()
      |> String.downcase()
      |> String.split(~r/\s+/, trim: true)

    case words do
      [] ->
        entries

      words ->
        Enum.filter(entries, fn %{command: cmd} ->
          haystack = build_haystack(cmd)
          Enum.all?(words, &String.contains?(haystack, &1))
        end)
    end
  end

  @doc """
  Starts one unlinked async search task per provider exporting `search/2` when
  the trimmed query is at least #{@min_search_length} characters long.

  Each task sends `{:command_palette_search_result, seq, provider_index, entries}`
  to `caller_pid` when done, and schedules
  `{:command_palette_search_timeout, seq, provider_index, pid}` after the read
  timeout (default 3 seconds).
  """
  @spec start_search(String.t(), Context.t(), pid(), non_neg_integer(), keyword()) ::
          [search_handle()]
  def start_search(query, %Context{} = context, caller_pid, seq, opts \\ [])
      when is_binary(query) and is_pid(caller_pid) and is_integer(seq) do
    trimmed = String.trim(query)

    if String.length(trimmed) < option(:min_search_length, @min_search_length) do
      []
    else
      timeout = Keyword.get(opts, :timeout, read_timeout())

      providers()
      |> Enum.with_index()
      |> Enum.filter(fn {mod, _index} -> exports?(mod, :search, 2) end)
      |> Enum.map(fn {mod, index} ->
        spawn_search_task(mod, index, trimmed, context, caller_pid, seq, timeout)
      end)
    end
  end

  @doc """
  Cancels timers, demonitors, and kills any in-flight search tasks.
  """
  @spec cancel_searches([search_handle()]) :: :ok
  def cancel_searches(handles) when is_list(handles) do
    Enum.each(handles, &cancel_search/1)
    :ok
  end

  @doc """
  Cancels and terminates a single search task handle.
  """
  @spec cancel_search(search_handle()) :: :ok
  def cancel_search(%{pid: pid, ref: ref, timer: timer}) do
    Process.cancel_timer(timer)
    Process.demonitor(ref, [:flush])
    _ = Task.Supervisor.terminate_child(@task_supervisor, pid)
    :ok
  end

  @doc """
  Combines filtered command entries and arrived search entries in provider
  order, groups them by `command.group` in order of first appearance, and caps
  each group at `max_per_group` (default #{@default_max_per_group}).
  """
  @spec group_entries([entry()], [entry()], keyword()) :: [{String.t(), [entry()]}]
  def group_entries(command_entries, search_entries, opts \\ []) do
    max_per_group =
      Keyword.get(opts, :max_per_group, option(:max_per_group, @default_max_per_group))

    all = command_entries ++ search_entries

    {order, grouped} =
      Enum.reduce(all, {[], %{}}, fn %{command: %{group: group}} = entry, {order, acc} ->
        case Map.fetch(acc, group) do
          {:ok, list} when length(list) < max_per_group ->
            {order, Map.put(acc, group, [entry | list])}

          {:ok, _full} ->
            {order, acc}

          :error ->
            {[group | order], Map.put(acc, group, [entry])}
        end
      end)

    order
    |> Enum.reverse()
    |> Enum.map(fn group -> {group, grouped |> Map.fetch!(group) |> Enum.reverse()} end)
  end

  @doc """
  Runs a command's `run` function in an unlinked supervised task so it is never
  cut off if the user closes the palette or navigates away.

  Sends `{:command_palette_action_result, result}` to `caller_pid` on
  completion. Any raise, exit, or invalid return value is logged and turned
  into `{:error, message}`.
  """
  @spec run_action(Command.t(), Context.t(), pid()) :: {:ok, pid()}
  def run_action(%Command{id: id, run: fun}, %Context{} = context, caller_pid)
      when is_function(fun, 1) and is_pid(caller_pid) do
    Task.Supervisor.start_child(@task_supervisor, fn ->
      result = execute_action(id, fun, context)
      send(caller_pid, {:command_palette_action_result, result})
    end)
  end

  @doc """
  Returns the default read timeout in milliseconds (configurable via
  `config :goodbase_web, :command_palette, read_timeout: ms`).
  """
  @spec read_timeout() :: pos_integer()
  def read_timeout do
    config = Application.get_env(:goodbase_web, :command_palette, [])

    case Keyword.keyword?(config) && Keyword.get(config, :read_timeout) do
      ms when is_integer(ms) and ms > 0 -> ms
      _other -> @default_read_timeout
    end
  end

  defp sanitize_providers(list, source \\ :configured)

  defp sanitize_providers(list, source) when is_list(list) do
    Enum.flat_map(list, fn
      {:hook, id} = marker when source == :extras and is_binary(id) ->
        [marker]

      mod when is_atom(mod) ->
        if Code.ensure_loaded?(mod) do
          [mod]
        else
          Logger.warning("command_palette: skipping unloaded provider #{inspect(mod)}")
          []
        end

      other ->
        Logger.warning("command_palette: skipping invalid provider #{inspect(other)}")
        []
    end)
  end

  defp sanitize_providers(other, _source) do
    Logger.warning("command_palette: expected :providers list, got #{inspect(other)}")
    []
  end

  defp exports?(mod, fun, arity) do
    Code.ensure_loaded?(mod) and function_exported?(mod, fun, arity)
  end

  defp spawn_search_task(mod, index, query, context, caller_pid, seq, timeout) do
    {:ok, pid} =
      Task.Supervisor.start_child(@task_supervisor, fn ->
        run_search_worker(mod, index, query, context, caller_pid, seq)
      end)

    ref = Process.monitor(pid)

    timer =
      Process.send_after(
        caller_pid,
        {:command_palette_search_timeout, seq, index, pid},
        timeout
      )

    %{provider: mod, index: index, pid: pid, ref: ref, timer: timer}
  end

  defp run_search_worker(mod, index, query, context, caller_pid, seq) do
    entries =
      case run_provider_read(mod, :search, fn -> mod.search(query, context) end) do
        {:ok, commands} -> build_entries(commands, "search:#{seq}:#{index}", index)
        :error -> []
      end

    send(caller_pid, {:command_palette_search_result, seq, index, entries})
  end

  defp collect_command_result(task, nil, mod, _index) do
    _ = Task.shutdown(task, :brutal_kill)
    Logger.warning("command_palette: #{inspect(mod)}.commands/1 timed out")
    []
  end

  defp collect_command_result(_task, {:ok, {:ok, commands}}, _mod, index) do
    build_entries(commands, "cmd:#{index}", index)
  end

  defp collect_command_result(_task, {:ok, :error}, _mod, _index), do: []

  defp collect_command_result(_task, {:exit, reason}, mod, _index) do
    Logger.warning("command_palette: #{inspect(mod)}.commands/1 exited: #{inspect(reason)}")
    []
  end

  defp run_provider_read(mod, callback, fun) do
    result = fun.()
    validate_command_list(mod, callback, result)
  rescue
    exception ->
      Logger.warning(
        "command_palette: #{inspect(mod)}.#{callback} raised: #{Exception.format(:error, exception, __STACKTRACE__)}"
      )

      :error
  catch
    kind, reason ->
      Logger.warning(
        "command_palette: #{inspect(mod)}.#{callback} failed (#{kind}): #{inspect(reason)}"
      )

      :error
  end

  defp validate_command_list(mod, callback, commands) when is_list(commands) do
    case Enum.find_value(commands, &invalid_reason/1) do
      nil ->
        {:ok, commands}

      reason ->
        Logger.warning(
          "command_palette: #{inspect(mod)}.#{callback} returned invalid command (#{inspect(reason)})"
        )

        :error
    end
  end

  defp validate_command_list(mod, callback, other) do
    Logger.warning(
      "command_palette: #{inspect(mod)}.#{callback} returned non-list: #{inspect(other)}"
    )

    :error
  end

  defp invalid_reason(cmd) do
    case Command.validate(cmd) do
      {:ok, _} -> nil
      {:error, reason} -> reason
    end
  end

  defp build_entries(commands, prefix, provider_index) do
    commands
    |> Enum.uniq_by(& &1.id)
    |> Enum.map(fn command ->
      %{
        key: "#{prefix}:#{command.id}",
        provider_index: provider_index,
        command: command
      }
    end)
  end

  defp build_haystack(%Command{title: title, keywords: keywords}) do
    [title | keywords] |> Enum.join(" ") |> String.downcase()
  end

  defp execute_action(id, fun, context) do
    case fun.(context) do
      :ok ->
        :ok

      {:ok, msg} when is_binary(msg) ->
        {:ok, msg}

      {:error, msg} when is_binary(msg) ->
        {:error, msg}

      {:navigate, path} when is_binary(path) ->
        if Command.internal_path?(path) do
          {:navigate, path}
        else
          Logger.warning(
            "command_palette: action #{inspect(id)} returned invalid path #{inspect(path)}"
          )

          {:error, @generic_action_error}
        end

      other ->
        Logger.warning(
          "command_palette: action #{inspect(id)} returned invalid result: #{inspect(other)}"
        )

        {:error, @generic_action_error}
    end
  rescue
    exception ->
      Logger.error(
        "command_palette: action #{inspect(id)} raised: #{Exception.format(:error, exception, __STACKTRACE__)}"
      )

      {:error, @generic_action_error}
  catch
    kind, reason ->
      Logger.error("command_palette: action #{inspect(id)} failed (#{kind}): #{inspect(reason)}")

      {:error, @generic_action_error}
  end
end
