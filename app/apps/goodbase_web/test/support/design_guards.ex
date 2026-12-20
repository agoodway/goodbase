defmodule GoodBaseWeb.DesignGuards do
  @moduledoc "Reusable visual-system checks for application templates and stylesheets."
  import ExUnit.Assertions

  @palette ~w(slate gray zinc neutral stone red orange amber yellow lime green emerald teal
              cyan sky blue indigo violet purple fuchsia pink rose black white)
  @utilities ~w(text bg border ring outline fill stroke from via to divide decoration accent
                caret shadow placeholder)

  @hex ~r/#(?:[0-9a-fA-F]{8}|[0-9a-fA-F]{6}|[0-9a-fA-F]{3,4})(?![\w-])/
  @palette_class ~r/(?<![\w-])(?:#{Enum.join(@utilities, "|")})-(?:#{Enum.join(@palette, "|")})(?:-\d{2,3})?(?![\w-])/

  @hand_written [
    {~r/(?<![\w-])btn(?:-[a-z]+)*(?![\w-])/, "use <.button>"},
    {~r/(?<![\w-])badge(?:-[a-z]+)*(?![\w-])/, "use <.status_badge> or <.tag>"},
    {~r/modal modal-open|(?<![\w-])modal-box(?![\w-])/,
     "use <.editor_dialog> or <.confirm_dialog>"},
    {~r/(?<![\w-])alert(?:-[a-z]+)*(?![\w-])/, "use <.notice> or <.flash>"},
    {~r/data-confirm/, "use <.confirm_dialog>"},
    {~r/(?<![\w-])outline-none(?![\w-])/, "keep a visible focus outline"}
  ]

  @doc "Checks a directory tree or list of template paths against the shared design rules."
  @spec assert_templates!(String.t() | [String.t()]) :: :ok
  def assert_templates!(root) when is_binary(root),
    do: assert_templates!(Path.wildcard(Path.join(root, "**/*.{ex,heex}")))

  def assert_templates!(paths) do
    assert paths != [], "no templates to scan"
    assert_clean(paths, @hex, "use a theme token")
    assert_clean(paths, @palette_class, "use a theme token")
    Enum.each(@hand_written, fn {pattern, advice} -> assert_clean(paths, pattern, advice) end)
  end

  @doc "Checks a stylesheet for hardcoded hex colours."
  @spec assert_css!(String.t()) :: :ok
  def assert_css!(path), do: assert_clean([path], @hex, "use an OKLCH theme token")

  defp assert_clean(paths, pattern, advice) do
    case offences(paths, pattern) do
      [] -> :ok
      found -> flunk("#{advice}:\n\n" <> Enum.join(found, "\n"))
    end
  end

  defp offences(paths, pattern) do
    for path <- paths,
        {line, number} <- path |> File.read!() |> scannable() |> Enum.with_index(1),
        Regex.match?(pattern, line) do
      "#{Path.relative_to_cwd(path)}:#{number}: #{String.trim(line)}"
    end
  end

  defp scannable(source) do
    source
    |> String.split("\n")
    |> Enum.map_reduce(false, fn line, in_doc? ->
      cond do
        in_doc? -> {"", String.trim(line) != ~s(""")}
        line =~ ~r/^\s*@(?:doc|moduledoc) """/ -> {"", true}
        line =~ ~r/^\s*(?:#|\/\*|\*|<%!--)/ -> {"", false}
        true -> {String.replace(line, ~r/doc: ".*?"|role="alert"/, ""), false}
      end
    end)
    |> elem(0)
  end
end
