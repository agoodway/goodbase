defmodule GoodBase.SearchWeb.Api.SearchJSON do
  @moduledoc """
  Wire shapes for the search API. Highlight ranges become half-open UTF-16
  code unit offsets here, so JavaScript can slice titles directly. Local and
  Phoenix callers keep Phase 1's UTF-8 byte offsets.
  """

  @doc "Discovery: permitted resources and the server's effective limits."
  def resources(resources, limits) do
    %{
      data:
        Enum.map(resources, fn resource ->
          %{
            name: Atom.to_string(resource.name),
            label: resource.label,
            operations: Enum.map(resource.operations, &Atom.to_string/1),
            filters:
              Map.new(resource.filters, fn {name, spec} ->
                {name,
                 %{
                   type: spec.type,
                   values: spec.values && Enum.map(spec.values, &Atom.to_string/1),
                   operators: spec.operators
                 }}
              end),
            metadata: resource.metadata
          }
        end),
      limits: limits
    }
  end

  @doc "A grouped page or a flat page with a top-level cursor."
  def page(page, true),
    do: %{data: Enum.map(page.results, &result/1), next_after: page.next_after}

  def page(page, false) do
    %{
      data: Enum.map(page.results, &result/1),
      groups: Enum.map(page.groups, &group/1),
      partial: page.partial?,
      warnings:
        Enum.map(page.warnings, &%{resource: to_string(&1.resource), reason: reason(&1.reason)})
    }
  end

  @doc "Suggestions or resolved records."
  def results(results), do: %{data: Enum.map(results, &result/1)}

  defp group(%{status: :failed} = group) do
    %{
      resource: to_string(group.resource),
      label: group.label,
      status: "failed",
      reason: reason(group.reason),
      retry_after: group.retry_after
    }
  end

  defp group(group) do
    %{
      resource: to_string(group.resource),
      label: group.label,
      status: "ok",
      next_after: group.next_after
    }
  end

  defp reason(reason) when reason in [:timeout, :resource_failed], do: to_string(reason)
  defp reason(_), do: "resource_failed"

  defp result(result) do
    %{
      resource: to_string(result.resource),
      id: result.id,
      title: result.title,
      subtitle: result.subtitle,
      description: result.description,
      icon: result.icon,
      image: result.image,
      badge: result.badge,
      path: result.path,
      metadata: result.metadata,
      highlights:
        Map.new(result.highlights, fn {key, ranges} ->
          {key, utf16_ranges(Map.fetch!(result, key), ranges)}
        end)
    }
  end

  # Regex.scan returns ordered, non-overlapping matches. Count each gap and match once.
  defp utf16_ranges(text, ranges) do
    {converted, _} =
      Enum.map_reduce(ranges, {0, 0}, fn range, {byte, units} ->
        start = units + utf16_units(text, byte, range.start)
        stop = start + utf16_units(text, range.start, range.end)
        {%{start: start, end: stop}, {range.end, stop}}
      end)

    converted
  end

  @doc "Converts a UTF-8 byte offset in `text` to a UTF-16 code unit offset."
  def utf16(text, offset), do: utf16_units(text, 0, offset)

  defp utf16_units(text, start, stop) do
    for <<codepoint::utf8 <- binary_part(text, start, stop - start)>>, reduce: 0 do
      units -> units + if(codepoint > 0xFFFF, do: 2, else: 1)
    end
  end
end
