mod common;
use common::{cli, config_file, fill};
use std::fs;
use tempfile::TempDir;

fn stored(home: &TempDir) -> serde_json::Value {
    serde_json::from_slice(&fs::read(home.path().join(config_file())).unwrap()).unwrap()
}

#[test]
fn named_config_preserves_default_and_masks_keys() {
    let h = TempDir::new().unwrap();
    let out = cli(
        &h,
        &[
            "configure",
            "--env=dev",
            "--url",
            "http://localhost:9999",
            "--api-key",
            "sk_1234567890abcdef",
        ],
        &[],
        "",
    );
    assert!(out.status.success());
    assert_eq!(
        String::from_utf8_lossy(&out.stdout),
        "Configuration saved for environment 'dev'.\n"
    );
    let args = ["configure", "--env", "prod", "--api-key", "sk_other"];
    assert!(cli(&h, &args, &[], "").status.success());
    let data = stored(&h);
    assert_eq!(data["default_env"], "dev");
    assert_eq!(data["environments"][0]["api_key"], "sk_1234567890abcdef");
    let show = cli(&h, &["configure", "show"], &[], "");
    let text = String::from_utf8_lossy(&show.stdout);
    assert!(text.contains("Default: dev\n"));
    assert!(text.contains("sk_1****cdef"));
    assert!(!text.contains("sk_1234567890abcdef"));
    assert!(!text.contains("Overrides:"));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = fs::metadata(h.path().join(config_file()))
            .unwrap()
            .permissions();
        assert_eq!(mode.mode() & 0o777, 0o600);
    }
}

#[test]
fn interactive_config_reads_both_lines_and_keeps_existing_values() {
    let h = TempDir::new().unwrap();
    let typed = "http://localhost:8123\n  sk_example \n";
    assert!(cli(&h, &["configure"], &[], typed).status.success());
    assert!(cli(&h, &["configure"], &[], "\n\n").status.success());
    let data = stored(&h);
    assert_eq!(data["environments"][0]["name"], "default");
    assert_eq!(data["environments"][0]["base_url"], "http://localhost:8123");
    assert_eq!(data["environments"][0]["api_key"], "sk_example");
}

#[test]
fn the_first_url_defaults_to_the_local_dev_server() {
    let h = TempDir::new().unwrap();
    assert!(
        cli(&h, &["configure"], &[], "\nsk_example\n")
            .status
            .success()
    );
    assert_eq!(
        stored(&h)["environments"][0]["base_url"],
        goodbase_cli::APP.default_url
    );
}

#[test]
fn malformed_config_is_preserved_and_reported() {
    let h = TempDir::new().unwrap();
    let path = h.path().join(config_file());
    let original = br#"{"default_env":"a","environments":[{"name":"a","api_key":"sk_keep"}],}"#;
    for args in [
        vec!["configure", "--env=b", "--api-key=sk_new"],
        vec!["configure", "show"],
        vec!["configure", "show", "--env", "a"],
        vec!["api", "GET", "/me"],
    ] {
        fs::write(&path, original).unwrap();
        let out = cli(&h, &args, &[], "");
        assert_eq!(fs::read(&path).unwrap(), original);
        assert!(!out.status.success());
        let error = String::from_utf8_lossy(&out.stderr);
        assert!(
            error.contains(&config_file()) && error.contains("trailing comma"),
            "{error}"
        );
    }
}

#[test]
fn saved_base_url_has_no_trailing_slashes() {
    let h = TempDir::new().unwrap();
    let args = ["configure", "--url=http://localhost:4000///"];
    assert!(cli(&h, &args, &[], "").status.success());
    assert_eq!(
        stored(&h)["environments"][0]["base_url"],
        "http://localhost:4000"
    );
}

#[test]
fn show_reports_active_overrides_with_the_key_masked() {
    let h = TempDir::new().unwrap();
    let vars = [("URL", "http://var"), ("API_KEY", "sk_1234567890abcdef")];
    let out = cli(&h, &["configure", "show"], &vars, "");
    let text = String::from_utf8_lossy(&out.stdout);
    assert!(
        text.contains(&fill("{PREFIX}_URL:     http://var\n")),
        "{text}"
    );
    assert!(
        text.contains(&fill("{PREFIX}_API_KEY: sk_1****cdef\n")),
        "{text}"
    );
    assert!(!text.contains("sk_1234567890abcdef"));
}

#[test]
fn configure_does_not_store_values_from_variables() {
    let h = TempDir::new().unwrap();
    let vars = [("URL", "http://var"), ("API_KEY", "sk_var_secret")];
    let args = ["configure", "--url", "http://flag"];
    assert!(cli(&h, &args, &vars, "").status.success());
    let file = fs::read_to_string(h.path().join(config_file())).unwrap();
    assert!(file.contains("http://flag"));
    assert!(!file.contains("http://var") && !file.contains("sk_var_secret"));
}

#[test]
fn configure_rejects_unknown_subcommands_and_options() {
    let h = TempDir::new().unwrap();
    let out = cli(&h, &["configure", "nope"], &[], "");
    assert!(
        String::from_utf8_lossy(&out.stderr)
            .starts_with("Error: Unknown configure subcommand: nope")
    );
    let out = cli(&h, &["configure", "show", "--url", "http://x"], &[], "");
    assert!(String::from_utf8_lossy(&out.stderr).starts_with("Error: Unknown option: --url"));
    assert!(!h.path().join(config_file()).exists());
}

#[test]
fn saving_without_a_key_says_so() {
    let h = TempDir::new().unwrap();
    let out = cli(
        &h,
        &["configure", "--url", "http://localhost:4000"],
        &[],
        "",
    );
    assert!(out.status.success());
    assert_eq!(
        String::from_utf8_lossy(&out.stdout),
        fill(
            "Configuration saved for environment 'default'.\n\
             No API key is set. Sign in with '{bin} login', or add a key with '{bin} configure --api-key <key>'.\n"
        )
    );
    // Blank answers at the prompts save no key either.
    let out = cli(&h, &["configure", "--env", "other"], &[], "");
    assert!(String::from_utf8_lossy(&out.stdout).contains(&fill(
        "Sign in with '{bin} login --env other', or add a key with '{bin} configure --env other --api-key <key>'."
    )));
    // Once a key is stored, the notice goes.
    let out = cli(&h, &["configure", "--api-key", "sk_example"], &[], "");
    assert_eq!(
        String::from_utf8_lossy(&out.stdout),
        "Configuration saved for environment 'default'.\n"
    );
}
