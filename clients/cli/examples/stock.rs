use goodbase_cli::{commands::registry, config::AppConfig, run_cli};

fn main() {
    run_cli(
        registry(AppConfig::default(), &[]),
        AppConfig::default().api_prefix,
    );
}
