# A compile-time dependency only, so start it for the HTTP tests.
{:ok, _} = Application.ensure_all_started(:goodbase_web)

ExUnit.start()
GoodBase.FeatureTags.configure_exclusions()
Ecto.Adapters.SQL.Sandbox.mode(GoodBase.Repo, :manual)

# Add the routines feature (as a product turning routines on does) and the
# fixture feature MCPCase's fixture server needs. The umbrella runs every
# app's tests in one VM, so add each only once.
config = Application.get_env(:goodbase, GoodBase.Authorization, [])
features = Keyword.get(config, :features, [])

added =
  Enum.reject(
    [GoodBase.Routines.Permissions, GoodBase.AuthorizationFixtures.FixtureFeature],
    &(&1 in features)
  )

Application.put_env(
  :goodbase,
  GoodBase.Authorization,
  Keyword.put(config, :features, features ++ added)
)

# Ensure the example routines are discoverable for these tests alongside any
# routines a user app configured in config/user_app.exs.
ensure = fn list, items -> list ++ Enum.reject(items, &(&1 in list)) end

registry =
  :goodbase_routines
  |> Application.get_env(GoodBase.Routines.Registry, [])
  |> Keyword.update(:apps, [:goodbase_routines], &ensure.(&1, [:goodbase_routines]))
  |> Keyword.update(
    :namespaces,
    [GoodBase.Routines.Example],
    &ensure.(&1, [GoodBase.Routines.Example])
  )

registry =
  Enum.reduce(
    [
      flows: [GoodBase.Routines.Example.Flows.GreetingFlow],
      actions: [
        GoodBase.Routines.Example.Actions.Greet,
        GoodBase.Routines.Example.Actions.StartGreetingFlow
      ],
      agents: [GoodBase.Routines.Example.Agents.GreeterAgent]
    ],
    registry,
    fn {key, examples}, acc ->
      case Keyword.get(acc, key) do
        list when is_list(list) -> Keyword.put(acc, key, ensure.(list, examples))
        _ -> acc
      end
    end
  )

Application.put_env(:goodbase_routines, GoodBase.Routines.Registry, registry)
