defmodule GoodBase.Features.Recipes do
  @moduledoc """
  The browser recipes `verify-goodbase` follows, read without running them.
  Upstream's are in `.claude/skills/verify-goodbase/features/` and a
  product's in `app/apps/<app>/verify/`, one Markdown file per recipe, whose
  file name without `.md` is the recipe ID. `README.md` is an index.

  Each recipe opens with front matter that lists the code it covers as
  `paths` globs from the repository root, as goodflows' `feature-file/1`
  describes:

      ---
      paths:
        - "app/apps/shop/lib/shop_web/live/orders_live/**"
      ---

  A step that proves a unit outcome carries a label such as
  `(orders.checkout: success)`, with the unit's full dotted ID. `problems/3`
  reports labels the catalog doesn't declare, missing or stale `paths`, and
  product recipe IDs that lack the app's name as a prefix or that upstream
  already uses. `steps/1` tells which recipes have a step for each outcome.
  """

  alias GoodBase.Features.Catalog

  @label ~r/\(([a-z0-9_]+(?:\.[a-z0-9_]+)+): ([a-z_]+)\)/
  @id ~r/\A[a-z0-9][a-z0-9_-]{0,63}\z/
  @upstream ".claude/skills/verify-goodbase/features"

  @type label :: %{unit: String.t(), outcome: String.t(), line: pos_integer()}
  @type recipe :: %{
          id: String.t(),
          path: String.t(),
          app: atom() | nil,
          front: {:ok, map()} | {:error, String.t()},
          labels: [label()]
        }

  @doc """
  Reads upstream's recipes and those of each active umbrella app, as
  config/config.exs lists them. `root` is the repository root, the parent
  of the umbrella.
  """
  @spec load(Path.t()) :: [recipe()]
  def load(root) do
    upstream = for file <- files(Path.join(root, @upstream)), do: read(root, file, nil)

    products =
      for app <- Application.get_env(:goodbase, :active_apps, []),
          file <- files(Path.join([root, "app", "apps", "#{app}", "verify"])),
          do: read(root, file, app)

    upstream ++ products
  end

  defp files(dir) do
    dir
    |> Path.join("*.md")
    |> Path.wildcard()
    |> Enum.reject(&(Path.basename(&1) == "README.md"))
  end

  @doc "Reads one recipe file. `app` is the umbrella app that owns it, or nil for upstream."
  @spec read(Path.t(), Path.t(), atom() | nil) :: recipe()
  def read(root, file, app) do
    {front, body, offset} = split(File.read!(file))

    %{
      id: Path.basename(file, ".md"),
      path: Path.relative_to(file, root),
      app: app,
      front: front,
      labels: labels(body, offset)
    }
  end

  @doc "The recipe IDs that label a step with each unit outcome."
  @spec steps([recipe()]) :: %{optional({String.t(), String.t()}) => [String.t()]}
  def steps(recipes) do
    for r <- recipes, l <- r.labels, reduce: %{} do
      acc -> Map.update(acc, {l.unit, l.outcome}, [r.id], &Enum.uniq(&1 ++ [r.id]))
    end
  end

  @doc "One problem per mistake, each naming the recipe file and the fix."
  @spec problems(Catalog.t(), [recipe()], Path.t()) :: [
          %{source: String.t(), message: String.t()}
        ]
  def problems(%Catalog{} = catalog, recipes, root) do
    units = Map.new(catalog.units, &{&1.id, &1})
    upstream = for r <- recipes, r.app == nil, into: MapSet.new(), do: r.id

    Enum.flat_map(recipes, fn r ->
      Enum.map(
        id(r, upstream) ++ front(r, root) ++ Enum.flat_map(r.labels, &label(&1, r, units)),
        &%{source: r.path, message: &1}
      )
    end) ++ duplicates(recipes)
  end

  defp id(%{app: nil} = r, _upstream), do: format(r.id)

  defp id(r, upstream) do
    prefix = String.replace("#{r.app}", "_", "-") <> "-"

    cond do
      format(r.id) != [] ->
        format(r.id)

      not String.starts_with?(r.id, prefix) ->
        taken =
          if r.id in upstream, do: " #{r.id} is upstream's #{@upstream}/#{r.id}.md, and", else: ""

        [
          "recipe ID #{r.id} must start with #{prefix}, the name of the app it belongs to, so it never takes an upstream recipe's name.#{taken} Rename the file to #{prefix}#{r.id}.md"
        ]

      r.id in upstream ->
        [
          "recipe ID #{r.id} is upstream's #{@upstream}/#{r.id}.md. Leave upstream's recipe alone and name this one #{r.id}-#{String.replace("#{r.app}", "_", "-")}.md, or another name upstream doesn't use"
        ]

      true ->
        []
    end
  end

  defp format(id) do
    if Regex.match?(@id, id),
      do: [],
      else: [
        "recipe ID #{id} must be 1 to 64 lowercase letters, digits, - and _, starting with a letter or digit. Rename the file"
      ]
  end

  defp front(%{front: {:error, reason}}, _root), do: [reason]

  defp front(%{front: {:ok, front}} = r, root) do
    case front do
      %{"id" => id} when id != r.id ->
        [
          "front matter id #{inspect(id)} differs from the file name. Remove id; the file name is the recipe ID"
        ]

      %{"paths" => [_ | _] = globs} ->
        for glob <- globs, Path.wildcard(Path.join(root, glob), match_dot: true) == [] do
          "paths glob #{inspect(glob)} matches no file. Point it at the code the recipe covers now"
        end

      _ ->
        [
          ~s(front matter needs paths, the globs of the code the recipe covers from the repository root, such as paths: ["app/apps/shop/lib/shop_web/live/orders_live/**"])
        ]
    end
  end

  defp label(l, r, units) do
    at = "line #{l.line}: (#{l.unit}: #{l.outcome})"

    case Map.fetch(units, l.unit) do
      {:ok, unit} ->
        declared = for o <- Catalog.outcomes(), is_map_key(unit.outcomes, o), do: "#{o}"

        if l.outcome in declared,
          do: [],
          else: [
            "#{at} names an outcome #{l.unit} doesn't declare. Label one of #{Enum.join(declared, ", ")}, or declare it in #{unit.source}"
          ]

      _ ->
        known = units |> Map.keys() |> Enum.sort() |> Enum.join(", ")

        [
          "#{at} names a unit no feature source declares#{if known != "", do: " (units: #{known})"}. Fix the label in #{r.path}, or declare the unit"
        ]
    end
  end

  # Two product apps can share a recipe ID, such as app a's a-b-orders and
  # app a_b's. Upstream's names are checked in id/2.
  defp duplicates(recipes) do
    products = Enum.filter(recipes, & &1.app)

    for {id, [_, _ | _] = same} <- Enum.group_by(products, & &1.id), r <- same do
      %{
        source: r.path,
        message:
          "recipe ID #{id} is also #{Enum.map_join(same -- [r], ", ", & &1.path)}. Give each recipe its own file name"
      }
    end
  end

  # Front matter is the block between a first line of --- and the next ---.
  defp split("---\n" <> rest) do
    case String.split(rest, ~r/^---[ \t]*$\n?/m, parts: 2) do
      [yaml, body] ->
        {parse(yaml), body, length(String.split(yaml, "\n")) + 1}

      [_] ->
        {{:error, "front matter has no closing --- line"}, rest, 1}
    end
  end

  defp split(body), do: {{:ok, %{}}, body, 0}

  # The keys feature-file/1 allows: id and title as strings, paths as a list.
  defp parse(yaml) do
    yaml
    |> String.split("\n")
    |> Enum.reject(&(String.trim(&1) == "" or String.starts_with?(String.trim(&1), "#")))
    |> parse(%{}, nil)
  end

  defp parse([], acc, _list), do: {:ok, acc}

  defp parse([line | rest], acc, list) do
    with {:ok, acc, list} <- entry(line, acc, list), do: parse(rest, acc, list)
  end

  defp entry(line, acc, list) do
    case {Regex.run(~r/\A(\w+):\s*(.*)\z/, line), Regex.run(~r/\A\s+-\s+(.+)\z/, line)} do
      {[_, "paths", ""], _} ->
        {:ok, Map.put(acc, "paths", []), "paths"}

      {[_, "paths", "[" <> _ = value], _} ->
        items = value |> String.trim() |> String.slice(1..-2//1) |> String.split(",", trim: true)
        with {:ok, globs} <- strings(items, "paths"), do: {:ok, Map.put(acc, "paths", globs), nil}

      {[_, key, value], _} when key in ["id", "title"] ->
        with {:ok, [s]} <- strings([value], key), do: {:ok, Map.put(acc, key, s), nil}

      {nil, [_, item]} when list != nil ->
        with {:ok, [s]} <- strings([item], list),
             do: {:ok, Map.update!(acc, list, &(&1 ++ [s])), list}

      _ ->
        {:error,
         "front matter line #{inspect(line)} is not id, title or a paths list. Write it as goodflows' feature-file/1 describes"}
    end
  end

  defp strings(values, key) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, acc} ->
      case Regex.run(~r/\A"((?:[^"\\]|\\.)*)"\z/, String.trim(value)) do
        [_, s] -> {:cont, {:ok, acc ++ [String.replace(s, ~S(\"), ~S("))]}}
        nil -> {:halt, {:error, "front matter #{key} must hold double-quoted strings"}}
      end
    end)
  end

  # Labels outside fenced code, with their line in the file.
  defp labels(body, offset) do
    {found, _fenced} =
      body
      |> String.split("\n")
      |> Enum.with_index(offset + 1)
      |> Enum.flat_map_reduce(false, &label_line/2)

    found
  end

  defp label_line({line, n}, fenced) do
    cond do
      String.starts_with?(String.trim_leading(line), ["```", "~~~"]) ->
        {[], not fenced}

      fenced ->
        {[], true}

      true ->
        {for([_, u, o] <- Regex.scan(@label, line), do: %{unit: u, outcome: o, line: n}), false}
    end
  end
end
