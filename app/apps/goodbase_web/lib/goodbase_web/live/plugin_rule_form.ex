defmodule GoodBaseWeb.PluginRuleForm do
  @moduledoc "Translates finite catalog controls into a rule document and a separate synthetic sample."
  alias GoodBase.Hooks.RuleEngine.Mapper

  @comparisons [
    {"equals", "eq"},
    {"does not equal", "neq"},
    {"is one of", "in"},
    {"exists", "exists"},
    {"is null", "is_null"}
  ]
  @ordered [
    {"is greater than", "gt"},
    {"is at least", "gte"},
    {"is less than", "lt"},
    {"is at most", "lte"}
  ]
  @groups [{"All conditions", "all"}, {"Any condition", "any"}, {"Negate condition", "not"}]

  @doc "Populates controls from an authorized document or starts with an empty trigger."
  def new(catalog, nil), do: build(catalog, %{})

  def new(catalog, doc) do
    action = doc["then"]

    params = %{
      "hook" => doc["hook"],
      "priority" => to_string(doc["priority"]),
      "action" => action["key"]
    }

    params = encode_condition(doc["when"], "/when", params)
    build(catalog, Enum.reduce(action["inputs"], params, &encode_mapping/2))
  end

  defp encode_mapping({id, %{"field" => field}}, p),
    do: Map.put(p, "/then/inputs/" <> id, "field:" <> field)

  defp encode_mapping({id, %{"literal" => nil}}, p), do: Map.put(p, "/then/inputs/" <> id, "null")

  defp encode_mapping({id, %{"literal" => value}}, p) do
    key = "/then/inputs/" <> id
    Map.merge(p, %{key => "literal", (key <> "/value") => to_string(value)})
  end

  defp encode_condition(%{"always" => true}, path, p), do: Map.put(p, path, "always")

  defp encode_condition(%{"not" => child}, path, p),
    do: encode_condition(child, path <> "/not", Map.put(p, path, "not"))

  defp encode_condition(%{"field" => id, "op" => op} = node, path, p) do
    values = List.wrap(node["value"])

    p =
      Map.merge(p, %{
        path => "field:" <> id,
        (path <> "/op") => op,
        (path <> "/count") => to_string(length(values))
      })

    Enum.reduce(Enum.with_index(values), p, fn {v, i}, acc ->
      Map.put(acc, "#{path}/value/#{i}", to_string(v))
    end)
  end

  defp encode_condition(node, path, p) do
    [{group, children}] = Map.to_list(node)
    p = Map.merge(p, %{path => group, (path <> "/count") => to_string(length(children))})

    Enum.reduce(Enum.with_index(children), p, fn {child, i}, acc ->
      encode_condition(child, "#{path}/#{group}/#{i}", acc)
    end)
  end

  @doc "Accepts only the displayed controls. Newly selected schemas start with fresh dependent values."
  def change(catalog, state, params) when is_map(params) do
    params = Map.reject(params, fn {k, _} -> String.starts_with?(k, "_unused_") end)

    if Map.keys(params) -- Map.keys(state.params) == [] and Enum.all?(params, &scalar_param?/1) do
      p = Map.merge(state.params, params)
      next = build(catalog, reset(p, state.params))
      if Enum.count(next.conditions, & &1[:node]) <= 32, do: {:ok, next}, else: {:error, :limit}
    else
      {:error, :invalid}
    end
  end

  def change(_, _, _), do: {:error, :invalid}

  defp scalar_param?({_, v}), do: is_binary(v) and byte_size(v) <= 1024 and String.valid?(v)

  defp reset(p, old) do
    cond do
      p["hook"] != old["hook"] ->
        Map.take(p, ~w(hook priority))

      p["action"] != old["action"] ->
        Map.take(p, ~w(hook priority action))

      true ->
        changed =
          for {k, v} <- p,
              v != old[k],
              String.starts_with?(k, "/when"),
              not String.contains?(k, "/value/"),
              do: k

        Map.reject(p, fn {k, _} -> Enum.any?(changed, &String.starts_with?(k, &1 <> "/")) end)
    end
  end

  defp build(catalog, p) do
    actions = Enum.filter(catalog, &(&1.hook == p["hook"]))
    choice = Enum.find(actions, &(&1.key == p["action"]))

    base = %{
      triggers: Enum.uniq_by(catalog, & &1.hook) |> Enum.map(& &1.hook),
      actions: Enum.map(actions, &{"#{&1.key} (#{&1.provider}, #{&1.kind})", &1.key}),
      params: %{
        "hook" => p["hook"] || "",
        "priority" => p["priority"] || "100",
        "action" => p["action"] || ""
      },
      choice: choice,
      doc: nil,
      conditions: [],
      mappings: [],
      samples: [],
      sample: %{}
    }

    if choice, do: populate(base, choice, p), else: base
  end

  defp populate(base, c, p) do
    {predicate, conditions} = condition(c, p, "/when", 1)
    {inputs, mappings} = collect(c.inputs, &mapping(&1, &2, c, p))
    {sample, samples} = collect(c.fields, &sample(&1, &2, p))
    params = Map.new(conditions ++ mappings ++ samples, &{&1.key, &1.value})

    doc = %{
      "format" => 1,
      "hook" => c.hook,
      "hook_version" => c.hook_version,
      "priority" => integer(base.params["priority"]),
      "when" => predicate,
      "then" => %{
        "provider" => c.provider,
        "kind" => c.kind,
        "key" => c.key,
        "version" => c.version,
        "inputs" => inputs
      }
    }

    %{
      base
      | params: Map.merge(base.params, params),
        doc: doc,
        conditions: conditions,
        mappings: mappings,
        samples: samples,
        sample: sample
    }
  end

  defp collect(schema, fun) do
    {values, controls} =
      Enum.sort(schema) |> Enum.map(fn {id, s} -> fun.(id, s) end) |> Enum.unzip()

    {Map.new(List.flatten(values)), List.flatten(controls)}
  end

  defp condition(%{kind: "override"}, _, _, _), do: {%{"always" => true}, []}

  defp condition(c, p, path, depth) do
    fields = for {id, %{predicate: true}} <- Enum.sort(c.fields), do: {id, "field:" <> id}
    groups = if depth < 5, do: @groups, else: []
    options = [{"Always", "always"}] ++ fields ++ groups

    selector =
      Map.put(select(path, condition_label(path), p[path] || "always", options), :node, true)

    {node, children} = branch(selector.value, c, p, path, depth)
    {node, [selector | children]}
  end

  defp condition_label("/when"), do: "Condition"

  defp condition_label("/when/" <> path) do
    position =
      path
      |> String.split("/")
      |> Enum.map_join(" ", fn
        "not" -> "except"
        "all" -> "all"
        "any" -> "any"
        number -> to_string(String.to_integer(number) + 1)
      end)

    "Condition · " <> position
  end

  defp branch("always", _, _, _, _), do: {%{"always" => true}, []}

  defp branch("not", c, p, path, depth) when depth < 5 do
    {node, controls} = condition(c, p, path <> "/not", depth + 1)
    {%{"not" => node}, controls}
  end

  defp branch(group, c, p, path, depth) when group in ~w(all any) and depth < 5 do
    {indices, count} = count(path, p, 31)

    {children, controls} =
      Enum.map(indices, &condition(c, p, "#{path}/#{group}/#{&1}", depth + 1)) |> Enum.unzip()

    {%{group => children}, [count | List.flatten(controls)]}
  end

  defp branch("field:" <> id, c, p, path, _) do
    case c.fields[id] do
      %{predicate: true} = s -> comparison(id, s, p, path)
      _ -> {%{}, []}
    end
  end

  defp branch(_, _, _, _, _), do: {%{}, []}

  defp count(path, p, max) do
    key = path <> "/count"
    options = Enum.map(1..max, &to_string/1)
    value = if p[key] in options, do: p[key], else: "2"
    {0..(String.to_integer(value) - 1), select(key, "Number of items", value, options)}
  end

  defp comparison(id, s, p, path) do
    key = path <> "/op"
    op = p[key] || "eq"
    ops = if s.type == :integer, do: @comparisons ++ @ordered, else: @comparisons
    operator = select(key, "Comparison", op, ops)
    leaf = %{"field" => id, "op" => op}

    case op do
      op when op in ~w(exists is_null) ->
        {leaf, [operator]}

      "in" ->
        {indices, count} = count(path, p, 20)

        {values, controls} =
          Enum.map(indices, &scalar("#{path}/value/#{&1}", "Value #{&1 + 1}", s, p))
          |> Enum.unzip()

        {Map.put(leaf, "value", values), [operator, count | controls]}

      _ ->
        {value, control} = scalar(path <> "/value/0", "Compare with", s, p)
        {Map.put(leaf, "value", value), [operator, control]}
    end
  end

  defp mapping(id, s, c, p) do
    key = "/then/inputs/" <> id

    sources =
      for f <- s[:from] || [],
          Mapper.mappable?(f, s, c.fields, c.hook_kind),
          do: {"Field · " <> f, "field:" <> f}

    literals = if s[:literal], do: [{"Constant", "literal"}] ++ null_option(s), else: []

    selector =
      select(key, "Source for #{id}", p[key] || "", [{"Leave unset", ""}] ++ sources ++ literals)

    mapping_value(selector, id, key, s, p)
  end

  defp mapping_value(selector, id, key, s, p) do
    case selector.value do
      "" ->
        {[], [selector]}

      "field:" <> f ->
        {[{id, %{"field" => f}}], [selector]}

      "null" ->
        {[{id, %{"literal" => nil}}], [selector]}

      "literal" ->
        {v, field} = scalar(key <> "/value", id, s, p)
        {[{id, %{"literal" => v}}], [selector, field]}

      _ ->
        {[{id, %{}}], [selector]}
    end
  end

  defp sample(id, s, p) do
    key = "/sample/" <> id
    omit = if s[:required] == false, do: [{"Omit", "omit"}], else: []
    options = [{"Value", "value"}] ++ omit ++ null_option(s)
    mode = p[key] || if(omit == [], do: "value", else: "omit")

    selectors =
      if length(options) > 1, do: [select(key, "Include #{id}", mode, options)], else: []

    case mode do
      "omit" ->
        {[], selectors}

      "null" ->
        {[{id, nil}], selectors}

      _ ->
        {v, field} = scalar(key <> "/value", id, s, p)
        {[{id, v}], selectors ++ [field]}
    end
  end

  defp null_option(s), do: if(s[:nullable], do: [{"Null", "null"}], else: [])

  defp select(key, label, value, options),
    do: %{key: key, label: label, value: value, type: "select", options: options}

  defp scalar(key, label, s, p) do
    value = p[key] || ""
    label = "#{label} (#{s.type})"

    case s.type do
      :integer ->
        {integer(value),
         %{key: key, label: label, type: "number", value: value, min: s[:min], max: s[:max]}}

      :boolean ->
        {Map.get(%{"true" => true, "false" => false}, value, value),
         select(key, label, value, ["", "true", "false"])}

      :enum ->
        {value, select(key, label, value, Enum.uniq(["" | s.values]))}

      _ ->
        {value,
         %{
           key: key,
           label: label,
           value: value,
           type: if(s.type == :string, do: "textarea", else: "text")
         }}
    end
  end

  defp integer(v) do
    case Integer.parse(v) do
      {n, ""} -> n
      _ -> v
    end
  end

  @doc "Describes a validated rule in execution order."
  def summary(doc) do
    action = doc["then"]
    inputs = Enum.map_join(Enum.sort(action["inputs"]), ", ", &describe_input/1)
    suffix = if inputs == "", do: "", else: " with " <> inputs

    "When #{doc["hook"]} occurs and #{describe(doc["when"])}, run #{action["provider"]} / #{action["key"]}#{suffix}."
  end

  defp describe_input({id, %{"field" => f}}), do: "#{id} from #{f}"
  defp describe_input({id, %{"literal" => v}}), do: "#{id} set to #{Jason.encode!(v)}"
  defp describe(%{"always" => true}), do: "no condition is required"
  defp describe(%{"not" => child}), do: "not (#{describe(child)})"

  defp describe(%{"field" => f, "op" => op} = node) do
    {label, _} = List.keyfind(@comparisons ++ @ordered, op, 1)
    suffix = if Map.has_key?(node, "value"), do: " " <> Jason.encode!(node["value"]), else: ""
    f <> " " <> label <> suffix
  end

  defp describe(node) do
    [{group, children}] = Map.to_list(node)
    join = if group == "all", do: " and ", else: " or "
    "(" <> Enum.map_join(children, join, &describe/1) <> ")"
  end
end
