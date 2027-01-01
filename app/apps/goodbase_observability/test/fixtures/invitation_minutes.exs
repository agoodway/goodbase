# Sparse, zero-based layout 1 bins. The input frequencies and expected rows
# are literal so neither writer nor report code supplies the test oracle.
%{
  minute: ~U[2026-12-21 12:00:00Z],
  metric: "operation",
  subject: "members.invite",
  revision: 1,
  layout: 1,
  collectors: [
    %{node: "east", boot: "boot-a", collector: "a", build: "old"},
    %{node: "west", boot: "boot-b", collector: "b", build: "old"},
    %{node: "north", boot: "boot-c", collector: "c", build: "new"}
  ],
  # {collector, outcome, duration_us, repetitions}
  samples: [
    {"a", :success, 1_000, 94},
    {"b", :success, 100_000, 6},
    {"c", :success, 5_000_000, 90},
    {"c", :failed, 1_001, 4},
    {"c", :exception, 80_000_001, 1},
    {"c", :invalid, 100, 3},
    {"c", :rejected, 101, 2}
  ],
  # {collector, outcome, count, sum_us, nonempty_bins}; all samples timed.
  rows: [
    {"a", :success, 94, 94_000, %{10 => 94}},
    {"b", :success, 6, 600_000, %{30 => 6}},
    {"c", :success, 90, 450_000_000, %{47 => 90}},
    {"c", :failed, 4, 4_004, %{11 => 4}},
    {"c", :exception, 1, 80_000_001, %{60 => 1}},
    {"c", :invalid, 3, 300, %{0 => 3}},
    {"c", :rejected, 2, 202, %{1 => 2}}
  ],
  reports: %{
    "old" => %{attempts: 100, eligible: 100, failures: 0, success_p95_us: 100_000},
    "new" => %{attempts: 100, eligible: 95, failures: 5, success_p95_us: 5_000_000}
  },
  restart: %{
    minute: ~U[2026-12-21 12:01:00Z],
    expected_nodes: ["east"],
    heartbeats: [
      %{node: "east", boot: "boot-a", collector: "a", build: "old", seconds: 23},
      %{node: "east", boot: "boot-d", collector: "d", build: "old", seconds: 32}
    ],
    samples: [{"a", :success, 1_000, 2}, {"d", :success, 100_000, 3}],
    rows: [{"a", :success, 2, 2_000, %{10 => 2}}, {"d", :success, 3, 300_000, %{30 => 3}}],
    expected: %{coverage: :partial, attempts: 5, success_p95_us: 100_000}
  },
  # {expected nodes, received heartbeats, invalidated collectors, samples, coverage, observed attempts}
  windows: [
    {~w(east west north), ~w(a b c), [], :all, :complete, 200},
    {~w(east west north), ~w(a b), [], :all, :partial, 100},
    {nil, ~w(a b c), [], :all, :unknown, 200},
    {~w(east west north), ~w(a b c), ["b"], :all, :partial, 200},
    {~w(east west north), ~w(a b c), [], :none, :complete, 0}
  ]
}
