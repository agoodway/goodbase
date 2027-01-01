defmodule GoodBase.Features.TagCheck do
  @moduledoc """
  Reads test files without running them and reports each test tagged with
  a unit or outcome the feature catalog doesn't declare, with its file,
  line and the fix. Tags count from `@moduletag`, `@describetag` and `@tag`,
  as ExUnit merges them, and must be literals.
  """

  alias GoodBase.Features.Catalog

  @doc "Test files of the umbrella's active apps, as config/config.exs lists them, under `root`."
  @spec files(Path.t()) :: [Path.t()]
  def files(root) do
    for app <- Application.fetch_env!(:goodbase, :active_apps),
        file <- Path.wildcard(Path.join([root, "apps", "#{app}", "test", "**", "*_test.exs"])),
        do: file
  end

  @doc "One message per mistake in `files`, each starting with the file and line."
  @spec problems(Catalog.t(), [Path.t()], Path.t()) :: [String.t()]
  def problems(%Catalog{} = catalog, files, root) do
    units = Map.new(catalog.units, &{&1.id, &1})

    Enum.flat_map(files, fn file ->
      where = Path.relative_to(file, root)

      case Code.string_to_quoted(File.read!(file), file: file, columns: false) do
        {:ok, ast} ->
          ast |> modules() |> Enum.flat_map(&body(&1, %{}, units, where))

        {:error, _} ->
          []
      end
    end)
  end

  defp modules(ast) do
    {_, found} =
      Macro.prewalk(ast, [], fn
        {:defmodule, _, [_, [do: body]]} = node, acc -> {node, [body | acc]}
        node, acc -> {node, acc}
      end)

    Enum.reverse(found)
  end

  # Walks a module or describe body in order, as ExUnit registers tests.
  defp body(body, inherited, units, where) do
    {problems, _} =
      body
      |> statements()
      |> Enum.reduce({[], {inherited, %{}}}, fn stmt, {acc, {scope, pending}} ->
        {found, state} = statement(stmt, scope, pending, units, where)
        {acc ++ found, state}
      end)

    problems
  end

  defp statements({:__block__, _, stmts}), do: stmts
  defp statements(stmt), do: [stmt]

  defp statement({:@, _, [{kind, meta, [arg]}]}, scope, pending, _units, where)
       when kind in [:moduletag, :describetag] do
    {tags, problems} = tags(arg, meta, where)
    {problems, {Map.merge(scope, tags), pending}}
  end

  defp statement({:@, _, [{:tag, meta, [arg]}]}, scope, pending, _units, where) do
    {tags, problems} = tags(arg, meta, where)
    {problems, {scope, Map.merge(pending, tags)}}
  end

  defp statement({:describe, _, [_name, [do: inner]]}, scope, _pending, units, where),
    do: {body(inner, scope, units, where), {scope, %{}}}

  defp statement({:test, meta, [name | _]}, scope, pending, units, where),
    do: {check(Map.merge(scope, pending), pending, name, meta[:line], units, where), {scope, %{}}}

  defp statement(_stmt, scope, pending, _units, _where), do: {[], {scope, pending}}

  defp tags(arg, meta, where) when is_list(arg) do
    Enum.reduce(arg, {%{}, []}, fn
      {:unit, value}, {tags, problems} when is_binary(value) ->
        {Map.put(tags, :unit, value), problems}

      {:outcome, value}, {tags, problems} when is_atom(value) ->
        {Map.put(tags, :outcome, value), problems}

      {key, value}, {tags, problems} when key in [:unit, :outcome] ->
        {Map.put(tags, key, :not_literal),
         problems ++
           [
             "#{where}:#{meta[:line]}: the #{key} tag is #{Macro.to_string(value)}. Write it as a literal, such as #{example(key)}, so the catalog check can read it"
           ]}

      _other, acc ->
        acc
    end)
  end

  defp tags(_arg, _meta, _where), do: {%{}, []}

  defp example(:unit), do: ~s(unit: "orders.checkout")
  defp example(:outcome), do: "outcome: :success"

  # A unit inherited from @moduletag or @describetag may go without an
  # outcome, for tests that prove none. A test's own unit tag may not.
  defp check(tags, own, name, line, units, where) do
    test = if is_binary(name), do: "test #{inspect(name)}", else: "a test"
    at = "#{where}:#{line}: #{test}"
    if :not_literal in Map.values(tags), do: [], else: tagged(tags, own, at, units)
  end

  defp tagged(%{unit: id, outcome: outcome}, _own, at, units) do
    case units do
      %{^id => unit} -> declared(unit, outcome, at)
      _ -> [unknown(id, units, at)]
    end
  end

  defp tagged(%{unit: id}, %{unit: _}, at, _units),
    do: [
      "#{at} is tagged unit: #{inspect(id)} with no outcome. Tag the outcome it proves, such as @tag outcome: :success"
    ]

  defp tagged(%{outcome: outcome}, _own, at, _units),
    do: [
      "#{at} is tagged outcome: #{inspect(outcome)} with no unit. Tag the unit too, such as @tag unit: \"orders.checkout\""
    ]

  defp tagged(_tags, _own, _at, _units), do: []

  defp declared(unit, outcome, at) do
    if Map.has_key?(unit.outcomes, outcome),
      do: [],
      else: [
        "#{at} is tagged outcome: #{inspect(outcome)}, which #{unit.id} doesn't declare. Tag one of #{declared(unit)}, or declare it in #{unit.source}"
      ]
  end

  @doc false
  def declared(unit),
    do:
      Enum.map_join(
        for(o <- Catalog.outcomes(), is_map_key(unit.outcomes, o), do: o),
        ", ",
        &inspect/1
      )

  defp unknown(id, units, at) do
    known = if units == %{}, do: "", else: " Units: #{units |> Map.keys() |> Enum.join(", ")}."

    "#{at} is tagged unit: #{inspect(id)}, which no feature source declares.#{known} Fix the tag, or declare the unit in a GoodBase.Features.Source registered under config :goodbase, :extra_feature_sources"
  end
end
