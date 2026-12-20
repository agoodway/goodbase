%{
  origin: ~U[2026-12-13 15:00:00Z],
  now: ~U[2026-12-13 15:00:10Z],
  policy: [
    enabled: true,
    deployment: "shop-prod",
    policy_version: 7,
    accounts: [
      %{
        id: "00000000-0000-4000-8000-000000000001",
        readers: [
          %{
            grant_id: "00000000-0000-4000-8001-000000000001",
            actor: :human,
            issued_at: ~U[2026-12-13 15:00:00Z],
            until: ~U[2026-12-13 23:00:00Z],
            rights: [:history, :incidents]
          }
        ],
        rules: []
      },
      %{
        id: "00000000-0000-4000-8000-000000000002",
        readers: [
          %{
            grant_id: "00000000-0000-4000-8001-000000000002",
            actor: :agent,
            issued_at: ~U[2026-12-13 15:00:00Z],
            until: ~U[2026-12-13 16:00:00Z],
            rights: [:history, :incidents]
          }
        ],
        rules: [
          %{
            id: "save-v1",
            kind: :slow_liveview,
            action: "save",
            threshold_ms: 750,
            link: :local_performance
          }
        ]
      }
    ]
  ],
  principals: [
    %{
      kind: :oauth_api_grant,
      account_id: "00000000-0000-4000-8000-000000000001",
      grant_id: "00000000-0000-4000-8001-000000000001",
      grant_generation: 1,
      member_id: "00000000-0000-4000-8002-000000000001",
      account_active: true,
      member_active: true,
      confirmed: true,
      status: :active,
      impersonating: false,
      scopes: ["api:read"],
      expires_at: ~U[2026-12-14 15:00:00Z],
      inspect: true,
      incidents: true
    },
    %{
      kind: :oauth_api_grant,
      account_id: "00000000-0000-4000-8000-000000000002",
      grant_id: "00000000-0000-4000-8001-000000000002",
      grant_generation: 1,
      member_id: "00000000-0000-4000-8002-000000000002",
      account_active: true,
      member_active: true,
      confirmed: true,
      status: :active,
      impersonating: false,
      scopes: ["api:read"],
      expires_at: ~U[2026-12-14 15:00:00Z],
      inspect: true,
      incidents: true
    }
  ],
  revocation: %{status: :revoked},
  observations: [
    %{
      kind: :observation,
      deployment: "shop-prod",
      account_id: "00000000-0000-4000-8000-000000000001",
      runtime_id: "ri_7946ced45017407cabb113734120fced",
      id: "obs_00000000000000000000000000000001_00000000000000000000000000000001",
      state: :sealed,
      projection: "prod-v1",
      expires_at: ~U[2026-12-13 15:01:01Z]
    },
    %{
      kind: :observation,
      deployment: "shop-prod",
      account_id: "00000000-0000-4000-8000-000000000002",
      runtime_id: "ri_00000000000000000000000000000002",
      id: "obs_00000000000000000000000000000001_00000000000000000000000000000002",
      state: :sealed,
      projection: "prod-v1",
      expires_at: ~U[2026-12-13 15:01:01Z]
    }
  ],
  trigger: %{
    deployment: "shop-prod",
    account_id: "00000000-0000-4000-8000-000000000002",
    runtime_id: "ri_00000000000000000000000000000002",
    rule_id: "save-v1",
    observation_id: "obs_00000000000000000000000000000001_00000000000000000000000000000002",
    trigger_event_id: "ev_00000000000000000000000000000008",
    link: :local_performance
  },
  terminal: %{
    action: "save",
    phase: :stop,
    kind: :handle_event,
    duration_us: 940_000,
    triggered_at: ~U[2026-12-13 15:00:01.940000Z]
  },
  incident: %{
    kind: :incident,
    deployment: "shop-prod",
    account_id: "00000000-0000-4000-8000-000000000002",
    runtime_id: "ri_00000000000000000000000000000002",
    id: "inc_00000000000000000000000000000001",
    state: :sealed,
    projection: "prod-v1",
    expires_at: ~U[2026-12-14 15:00:01.940000Z]
  },
  missing_sink: %{
    capabilities: :unavailable,
    previous: {:linked, "00000000-0000-4000-8003-000000000001"},
    state: :unavailable,
    reverse_lookup: :unsupported,
    delivery: :partial
  },
  pre_auth: %{
    request_id: "req_00000000000000000000000000000001",
    operation: :incident,
    at: ~U[2026-12-13 15:00:10Z],
    disposition: :denied,
    reason: :unauthenticated
  },
  hidden: %{
    foreign: "inc_00000000000000000000000000000001",
    unknown: "inc_00000000000000000000000000000002",
    expired_at: ~U[2026-12-14 15:00:01.940000Z],
    result: {:error, :not_found}
  }
}
