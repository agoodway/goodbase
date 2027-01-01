defmodule GoodBase.Deploy.UnitResults do
  @moduledoc """
  Ships the deployed commit's test results inside its release.

  `mix test` writes a full run to `<dir>/<commit>.json` (see
  `GoodBase.Features.Results`). Before a deploy builds its image, this copies
  that one file to `app/rel/overlays/unit_results/`, which `mix release`
  copies to `unit_results/<commit>.json` in the release root, and removes it
  after the deploy. Fly and SSH both build from `app/`, so both carry it.

  Nothing is shipped, and the deploy goes on, when `app/` has changes,
  when the commit has no full run, or when the file is not that commit's
  full run. A partial run, `<commit>.partial.json`, is never shipped.
  """

  @stage ["rel", "overlays", "unit_results"]

  @type shipped :: %{included: true, file: String.t()} | %{included: false, reason: String.t()}

  @doc """
  Runs `fun` with the commit's results staged in `app`, then removes them.
  Returns `fun`'s result and what was shipped.
  """
  @spec with_staged(%{app: Path.t(), source: Path.t(), dirty: boolean()}, String.t(), (-> a)) ::
          {a, shipped()}
        when a: var
  def with_staged(%{app: app, source: source, dirty: dirty}, revision, fun) do
    dir = Path.join([app | @stage])
    File.rm_rf!(dir)

    try do
      shipped = stage(dir, source, revision, dirty)
      {fun.(), shipped}
    after
      File.rm_rf!(dir)
    end
  end

  defp stage(_dir, _source, revision, true),
    do:
      none("app/ has uncommitted changes, so no test run of #{short(revision)} matches the image")

  defp stage(dir, source, revision, false) do
    name = revision <> ".json"
    path = Path.join(source, name)

    case File.read(path) do
      {:ok, body} ->
        if full_run?(body, revision) do
          File.mkdir_p!(dir)
          File.write!(Path.join(dir, name), body)
          %{included: true, file: "unit_results/" <> name}
        else
          none("#{path} is not a full test run of #{short(revision)}")
        end

      {:error, _} ->
        kind =
          if File.exists?(Path.join(source, revision <> ".partial.json")),
            do: "only a partial",
            else: "no"

        none("#{source} has #{kind} test run of #{short(revision)}")
    end
  end

  defp full_run?(body, revision) do
    match?(
      {:ok,
       %{
         "format" => 1,
         "commit" => ^revision,
         "partial" => false,
         "run_at" => <<_, _::binary>>,
         "results" => results
       }}
      when is_list(results),
      JSON.decode(body)
    )
  end

  defp none(reason), do: %{included: false, reason: reason}
  defp short(revision), do: String.slice(revision, 0, 7)
end
