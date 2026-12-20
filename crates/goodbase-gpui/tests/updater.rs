use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64_STANDARD;
use ed25519_dalek::{Signer, SigningKey};
use goodbase_client::{HttpMethod, StubTransport};
use goodbase_gpui::updater::{
    InstallKind, MockUpdateInstaller, PlatformUpdateInstaller, RestartHandoff, UpdateManifest,
    UpdateStatus, Updater, UpdaterConfig, UpdaterError, canonical_update_signing_payload,
    current_platform_target, detect_install_kind_for, sha256_hex, verify_ed25519_signature,
    verify_sha256_hex,
};
use rand::RngCore;
use rand::rngs::OsRng;
use serde_json::json;

const FEED_URL: &str = "https://releases.example.com/desktop/latest.json";
const ARTIFACT_URL: &str =
    "https://releases.example.com/desktop/v0.2.0/goodbase-desktop-0.2.0-linux-x86_64.AppImage";
const TARGET: &str = "linux-x86_64";

static TEMP_DIR_COUNTER: AtomicU64 = AtomicU64::new(0);

struct TempTestDir {
    path: PathBuf,
}

impl TempTestDir {
    fn new(label: &str) -> Self {
        let id = TEMP_DIR_COUNTER.fetch_add(1, Ordering::Relaxed);
        let path = std::env::temp_dir().join(format!(
            "goodbase-gpui-updater-{label}-{}-{id}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&path);
        fs::create_dir_all(&path).expect("create temp test dir");
        Self { path }
    }

    fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for TempTestDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

fn generate_signing_key() -> SigningKey {
    let mut secret = [0u8; 32];
    OsRng.fill_bytes(&mut secret);
    SigningKey::from_bytes(&secret)
}

fn public_key_b64(key: &SigningKey) -> String {
    BASE64_STANDARD.encode(key.verifying_key().to_bytes())
}

fn sign_b64(key: &SigningKey, payload: &[u8]) -> String {
    BASE64_STANDARD.encode(key.sign(payload).to_bytes())
}

fn sign_release_b64(key: &SigningKey, version: &str, target: &str, sha256: &str) -> String {
    let payload = canonical_update_signing_payload(version, target, sha256);
    sign_b64(key, &payload)
}

fn manifest_json(
    version: &str,
    target: &str,
    artifact_url: &str,
    signature: &str,
    sha256: Option<&str>,
) -> serde_json::Value {
    let mut platform = json!({
        "url": artifact_url,
        "signature": signature,
    });
    if let Some(digest) = sha256 {
        platform["sha256"] = json!(digest);
    }

    json!({
        "version": version,
        "pub_date": "2026-12-15T10:00:00Z",
        "notes": format!("Goodbase {version}"),
        "platforms": {
            target: platform,
        }
    })
}

#[tokio::test]
async fn unconfigured_updater_stays_disabled_and_makes_zero_http_requests() {
    let transport = Arc::new(StubTransport::new());
    let installer = Arc::new(MockUpdateInstaller::new());
    let mut updater = Updater::new(
        None,
        "0.1.0",
        TARGET,
        InstallKind::SelfManagedBundle,
        Arc::clone(&transport) as Arc<dyn goodbase_client::Transport>,
    )
    .with_installer(Arc::clone(&installer) as Arc<dyn goodbase_gpui::updater::UpdateInstaller>);

    assert_eq!(updater.status(), &UpdateStatus::Disabled);

    let status = updater
        .check_for_updates()
        .await
        .expect("disabled updater check is a no-op");
    assert_eq!(status, UpdateStatus::Disabled);
    assert_eq!(updater.status(), &UpdateStatus::Disabled);
    assert!(transport.requests().is_empty());
    assert_eq!(installer.stage_count(), 0);
    assert_eq!(
        updater.apply_staged_update(Some("acme")),
        Err(UpdaterError::Disabled)
    );
}

#[tokio::test]
async fn up_to_date_and_older_manifest_versions_stay_idle() {
    let key = generate_signing_key();
    let config = UpdaterConfig::new(FEED_URL, public_key_b64(&key));

    for (current, latest) in [
        ("0.2.0", "0.2.0"),
        ("0.3.0", "0.2.9"),
        ("1.0.0", "1.0.0-rc.1"),
    ] {
        let transport = Arc::new(StubTransport::new());
        transport.stub_json(
            HttpMethod::Get,
            FEED_URL,
            manifest_json(latest, TARGET, ARTIFACT_URL, "", None),
        );
        let installer = Arc::new(MockUpdateInstaller::new());

        let mut updater = Updater::new(
            Some(config.clone()),
            current,
            TARGET,
            InstallKind::SelfManagedBundle,
            Arc::clone(&transport) as Arc<dyn goodbase_client::Transport>,
        )
        .with_installer(Arc::clone(&installer) as Arc<dyn goodbase_gpui::updater::UpdateInstaller>);

        let status = updater
            .check_for_updates()
            .await
            .expect("up-to-date check succeeds");
        assert_eq!(status, UpdateStatus::Idle);
        assert_eq!(updater.status(), &UpdateStatus::Idle);
        assert_eq!(transport.requests().len(), 1);
        assert_eq!(transport.requests()[0].path, FEED_URL);
        assert_eq!(installer.stage_count(), 0);
        assert!(updater.staged_update().is_none());
    }
}

#[tokio::test]
async fn valid_signed_update_verifies_stages_and_preserves_restart_handoff() {
    let key = generate_signing_key();
    let payload = b"goodbase-desktop-0.2.0-verified-binary-payload";
    let digest = sha256_hex(payload);
    let signature = sign_release_b64(&key, "0.2.0", TARGET, &digest);

    let transport = Arc::new(StubTransport::new());
    transport.stub_json(
        HttpMethod::Get,
        FEED_URL,
        manifest_json("0.2.0", TARGET, ARTIFACT_URL, &signature, Some(&digest)),
    );
    transport.stub_status(HttpMethod::Get, ARTIFACT_URL, 200, payload.to_vec());

    let installer = Arc::new(MockUpdateInstaller::new());
    let mut updater = Updater::new(
        Some(UpdaterConfig::new(FEED_URL, public_key_b64(&key))),
        "0.1.0",
        TARGET,
        InstallKind::SelfManagedBundle,
        Arc::clone(&transport) as Arc<dyn goodbase_client::Transport>,
    )
    .with_installer(Arc::clone(&installer) as Arc<dyn goodbase_gpui::updater::UpdateInstaller>);

    let status = updater
        .check_for_updates()
        .await
        .expect("signed update succeeds");
    assert_eq!(
        status,
        UpdateStatus::ReadyToRestart {
            version: "0.2.0".to_string(),
        }
    );
    assert_eq!(updater.status(), &status);
    assert_eq!(transport.requests().len(), 2);
    assert_eq!(transport.requests()[0].path, FEED_URL);
    assert_eq!(transport.requests()[1].path, ARTIFACT_URL);

    let staged_calls = installer.staged_calls();
    assert_eq!(staged_calls.len(), 1);
    assert_eq!(staged_calls[0].0.version, "0.2.0");
    assert_eq!(staged_calls[0].0.sha256, digest);
    assert_eq!(staged_calls[0].0.byte_len, payload.len());
    assert_eq!(staged_calls[0].1, payload);

    let staged = updater.staged_update().expect("staged update metadata");
    let handoff = updater.prepare_restart_handoff(Some("acme-corp"));
    assert_eq!(
        handoff,
        RestartHandoff {
            target_version: Some("0.2.0".to_string()),
            staged_path: Some(staged.staged_path.clone()),
            active_account_slug: Some("acme-corp".to_string()),
        }
    );

    let applied_handoff = updater
        .apply_staged_update(Some("  acme-corp  "))
        .expect("apply_staged_update invokes installer");
    assert_eq!(applied_handoff, handoff);
    assert_eq!(installer.relaunch_count(), 1);
    assert_eq!(&installer.relaunched_calls()[0], staged);
}

#[tokio::test]
async fn platform_installer_stages_atomically_rejects_non_packaged_swap_and_catches_tampering() {
    let key = generate_signing_key();
    let payload = b"goodbase-desktop-0.2.1-disk-staging-payload";
    let digest = sha256_hex(payload);
    let signature = sign_release_b64(&key, "0.2.1", TARGET, &digest);
    let temp_dir = TempTestDir::new("atomic-stage");

    let transport = Arc::new(StubTransport::new());
    transport.stub_json(
        HttpMethod::Get,
        FEED_URL,
        manifest_json("0.2.1", TARGET, ARTIFACT_URL, &signature, Some(&digest)),
    );
    transport.stub_status(HttpMethod::Get, ARTIFACT_URL, 200, payload.to_vec());

    let installer = Arc::new(PlatformUpdateInstaller::new(temp_dir.path()));
    let mut updater = Updater::new(
        Some(UpdaterConfig::new(FEED_URL, public_key_b64(&key))),
        "0.2.0",
        TARGET,
        InstallKind::SelfManagedBundle,
        Arc::clone(&transport) as Arc<dyn goodbase_client::Transport>,
    )
    .with_installer(installer);

    let status = updater
        .check_for_updates()
        .await
        .expect("signed update stages on disk");
    assert_eq!(
        status,
        UpdateStatus::ReadyToRestart {
            version: "0.2.1".to_string(),
        }
    );

    let staged = updater.staged_update().expect("staged file metadata");
    assert_eq!(fs::read(&staged.staged_path).unwrap(), payload);

    let entries: Vec<_> = fs::read_dir(temp_dir.path())
        .unwrap()
        .map(|entry| entry.unwrap().file_name())
        .collect();
    assert_eq!(entries.len(), 1);

    let err = updater
        .apply_staged_update(Some("ops-team"))
        .expect_err("non-packaged process must not silently report bundle swap ok");
    match err {
        UpdaterError::Io(message) => {
            assert!(
                message.contains("automatic bundle swap requires a packaged native install"),
                "unexpected error message: {message}"
            );
            assert!(
                message.contains(&staged.staged_path.display().to_string()),
                "error should report staged path, got: {message}"
            );
        }
        other => panic!("expected UpdaterError::Io, got {other:?}"),
    }

    fs::write(&staged.staged_path, b"corrupted-after-staging").unwrap();
    assert_eq!(
        updater.apply_staged_update(Some("ops-team")),
        Err(UpdaterError::DigestMismatch)
    );
}

#[tokio::test]
async fn missing_or_empty_sha256_fails_closed_without_staging() {
    let key = generate_signing_key();
    let payload = b"goodbase-desktop-0.2.1-bytes";
    let digest = sha256_hex(payload);
    let signature = sign_release_b64(&key, "0.2.1", TARGET, &digest);

    for missing_sha256 in [None, Some(""), Some("   ")] {
        let transport = Arc::new(StubTransport::new());
        transport.stub_json(
            HttpMethod::Get,
            FEED_URL,
            manifest_json("0.2.1", TARGET, ARTIFACT_URL, &signature, missing_sha256),
        );
        transport.stub_status(HttpMethod::Get, ARTIFACT_URL, 200, payload.to_vec());

        let installer = Arc::new(MockUpdateInstaller::new());
        let mut updater = Updater::new(
            Some(UpdaterConfig::new(FEED_URL, public_key_b64(&key))),
            "0.2.0",
            TARGET,
            InstallKind::SelfManagedBundle,
            Arc::clone(&transport) as Arc<dyn goodbase_client::Transport>,
        )
        .with_installer(Arc::clone(&installer) as Arc<dyn goodbase_gpui::updater::UpdateInstaller>);

        let err = updater
            .check_for_updates()
            .await
            .expect_err("missing or empty sha256 must fail closed");
        assert_eq!(err, UpdaterError::DigestMismatch);
        assert_eq!(updater.status(), &UpdateStatus::Idle);
        assert_eq!(installer.stage_count(), 0);
        assert_eq!(transport.requests().len(), 1);
    }
}

#[tokio::test]
async fn tampered_archive_bytes_fail_closed_without_invoking_installer_or_touching_disk() {
    let key = generate_signing_key();
    let original_payload = b"legitimate-release-bytes";
    let tampered_payload = b"tampered-release-bytes!!";
    let original_digest = sha256_hex(original_payload);
    let original_signature = sign_release_b64(&key, "0.2.0", TARGET, &original_digest);

    {
        let temp_dir = TempTestDir::new("tampered-sha256");
        let transport = Arc::new(StubTransport::new());
        transport.stub_json(
            HttpMethod::Get,
            FEED_URL,
            manifest_json(
                "0.2.0",
                TARGET,
                ARTIFACT_URL,
                &original_signature,
                Some(&original_digest),
            ),
        );
        transport.stub_status(
            HttpMethod::Get,
            ARTIFACT_URL,
            200,
            tampered_payload.to_vec(),
        );

        let mut updater = Updater::new(
            Some(UpdaterConfig::new(FEED_URL, public_key_b64(&key))),
            "0.1.0",
            TARGET,
            InstallKind::SelfManagedBundle,
            Arc::clone(&transport) as Arc<dyn goodbase_client::Transport>,
        )
        .with_installer(Arc::new(PlatformUpdateInstaller::new(temp_dir.path())));

        let err = updater
            .check_for_updates()
            .await
            .expect_err("tampered payload must fail SHA-256 verification");
        assert_eq!(err, UpdaterError::DigestMismatch);
        assert_eq!(updater.status(), &UpdateStatus::Idle);
        assert!(updater.staged_update().is_none());
        assert_eq!(fs::read_dir(temp_dir.path()).unwrap().count(), 0);
    }

    {
        let attacker_digest = sha256_hex(tampered_payload);
        let transport = Arc::new(StubTransport::new());
        transport.stub_json(
            HttpMethod::Get,
            FEED_URL,
            manifest_json(
                "0.2.0",
                TARGET,
                ARTIFACT_URL,
                &original_signature,
                Some(&attacker_digest),
            ),
        );
        transport.stub_status(
            HttpMethod::Get,
            ARTIFACT_URL,
            200,
            tampered_payload.to_vec(),
        );

        let installer = Arc::new(MockUpdateInstaller::new());
        let mut updater = Updater::new(
            Some(UpdaterConfig::new(FEED_URL, public_key_b64(&key))),
            "0.1.0",
            TARGET,
            InstallKind::SelfManagedBundle,
            Arc::clone(&transport) as Arc<dyn goodbase_client::Transport>,
        )
        .with_installer(Arc::clone(&installer) as Arc<dyn goodbase_gpui::updater::UpdateInstaller>);

        let err = updater
            .check_for_updates()
            .await
            .expect_err("forged digest with invalid signature must fail closed");
        assert_eq!(err, UpdaterError::InvalidSignature);
        assert_eq!(updater.status(), &UpdateStatus::Idle);
        assert_eq!(installer.stage_count(), 0);
    }
}

#[tokio::test]
async fn version_downgrade_and_target_replay_attacks_fail_closed() {
    let key = generate_signing_key();
    let old_release_bytes = b"genuinely-signed-1.0.0-binary";
    let old_release_digest = sha256_hex(old_release_bytes);
    let genuine_v1_sig = sign_release_b64(&key, "1.0.0", TARGET, &old_release_digest);
    let other_target_sig = sign_release_b64(&key, "1.0.0", "darwin-aarch64", &old_release_digest);
    let raw_bytes_sig = sign_b64(&key, old_release_bytes);

    let replay_cases = [
        ("version rollback replay", "2.0.0", "9.9.9", &genuine_v1_sig),
        ("cross-target replay", "0.9.0", "1.0.0", &other_target_sig),
        (
            "raw binary signature without canonical envelope",
            "0.9.0",
            "1.0.0",
            &raw_bytes_sig,
        ),
    ];

    for (label, current_version, claimed_version, signature) in replay_cases {
        let transport = Arc::new(StubTransport::new());
        transport.stub_json(
            HttpMethod::Get,
            FEED_URL,
            manifest_json(
                claimed_version,
                TARGET,
                ARTIFACT_URL,
                signature,
                Some(&old_release_digest),
            ),
        );
        transport.stub_status(
            HttpMethod::Get,
            ARTIFACT_URL,
            200,
            old_release_bytes.to_vec(),
        );

        let installer = Arc::new(MockUpdateInstaller::new());
        let mut updater = Updater::new(
            Some(UpdaterConfig::new(FEED_URL, public_key_b64(&key))),
            current_version,
            TARGET,
            InstallKind::SelfManagedBundle,
            Arc::clone(&transport) as Arc<dyn goodbase_client::Transport>,
        )
        .with_installer(Arc::clone(&installer) as Arc<dyn goodbase_gpui::updater::UpdateInstaller>);

        let err = updater
            .check_for_updates()
            .await
            .expect_err("replay attack must fail closed");
        assert_eq!(
            err,
            UpdaterError::InvalidSignature,
            "expected InvalidSignature for `{label}`"
        );
        assert_eq!(installer.stage_count(), 0, "installer ran for `{label}`");
        assert_eq!(updater.status(), &UpdateStatus::Idle);
    }
}

#[tokio::test]
async fn wrong_empty_or_mismatched_key_signatures_fail_closed_without_staging() {
    let signing_key = generate_signing_key();
    let other_key = generate_signing_key();
    let payload = b"goodbase-desktop-0.2.0-bytes";
    let digest = sha256_hex(payload);

    let wrong_message_sig = sign_b64(&signing_key, b"different-message");
    let valid_sig = sign_release_b64(&signing_key, "0.2.0", TARGET, &digest);

    let cases = [
        ("empty signature", public_key_b64(&signing_key), ""),
        ("whitespace signature", public_key_b64(&signing_key), "   "),
        (
            "malformed base64 signature",
            public_key_b64(&signing_key),
            "!!!not-base64!!!",
        ),
        (
            "wrong message signature",
            public_key_b64(&signing_key),
            wrong_message_sig.as_str(),
        ),
        (
            "wrong public key",
            public_key_b64(&other_key),
            valid_sig.as_str(),
        ),
    ];

    for (label, configured_pub_key, manifest_sig) in cases {
        let transport = Arc::new(StubTransport::new());
        transport.stub_json(
            HttpMethod::Get,
            FEED_URL,
            manifest_json("0.2.0", TARGET, ARTIFACT_URL, manifest_sig, Some(&digest)),
        );
        transport.stub_status(HttpMethod::Get, ARTIFACT_URL, 200, payload.to_vec());

        let installer = Arc::new(MockUpdateInstaller::new());
        let mut updater = Updater::new(
            Some(UpdaterConfig::new(FEED_URL, configured_pub_key)),
            "0.1.0",
            TARGET,
            InstallKind::SelfManagedBundle,
            Arc::clone(&transport) as Arc<dyn goodbase_client::Transport>,
        )
        .with_installer(Arc::clone(&installer) as Arc<dyn goodbase_gpui::updater::UpdateInstaller>);

        let err = updater
            .check_for_updates()
            .await
            .expect_err("invalid signature case must fail closed");
        assert_eq!(
            err,
            UpdaterError::InvalidSignature,
            "expected InvalidSignature for case `{label}`"
        );
        assert_eq!(installer.stage_count(), 0, "installer ran for `{label}`");
        assert_eq!(updater.status(), &UpdateStatus::Idle);
    }
}

#[tokio::test]
async fn system_package_manager_reports_update_without_downloading_archive() {
    let key = generate_signing_key();
    let transport = Arc::new(StubTransport::new());
    transport.stub_json(
        HttpMethod::Get,
        FEED_URL,
        manifest_json("0.3.0", TARGET, ARTIFACT_URL, "ignored", None),
    );
    let installer = Arc::new(MockUpdateInstaller::new());

    let mut updater = Updater::new(
        Some(UpdaterConfig::new(FEED_URL, public_key_b64(&key))),
        "0.2.0",
        TARGET,
        InstallKind::SystemPackageManager,
        Arc::clone(&transport) as Arc<dyn goodbase_client::Transport>,
    )
    .with_installer(Arc::clone(&installer) as Arc<dyn goodbase_gpui::updater::UpdateInstaller>);

    let status = updater
        .check_for_updates()
        .await
        .expect("package-managed check succeeds");
    assert_eq!(
        status,
        UpdateStatus::ManagedByPackageManager {
            version: "0.3.0".to_string(),
        }
    );
    assert_eq!(updater.status(), &status);
    assert_eq!(transport.requests().len(), 1);
    assert_eq!(transport.requests()[0].path, FEED_URL);
    assert_eq!(installer.stage_count(), 0);
    assert!(updater.staged_update().is_none());
}

#[tokio::test]
async fn plain_http_feed_and_artifact_urls_are_rejected_unless_explicitly_allowed_in_tests() {
    let key = generate_signing_key();
    let payload = b"goodbase-desktop-0.2.0";
    let digest = sha256_hex(payload);
    let signature = sign_release_b64(&key, "0.2.0", TARGET, &digest);
    let insecure_feed = "http://releases.example.com/desktop/latest.json";
    let insecure_artifact =
        "http://releases.example.com/desktop/v0.2.0/goodbase-desktop-0.2.0-linux-x86_64.AppImage";

    {
        let transport = Arc::new(StubTransport::new());
        let mut updater = Updater::new(
            Some(UpdaterConfig::new(insecure_feed, public_key_b64(&key))),
            "0.1.0",
            TARGET,
            InstallKind::SelfManagedBundle,
            Arc::clone(&transport) as Arc<dyn goodbase_client::Transport>,
        );

        let err = updater
            .check_for_updates()
            .await
            .expect_err("plain http feed URL must be rejected");
        assert!(matches!(err, UpdaterError::InvalidConfig(_)));
        assert!(transport.requests().is_empty());
    }

    {
        let transport = Arc::new(StubTransport::new());
        transport.stub_json(
            HttpMethod::Get,
            FEED_URL,
            manifest_json(
                "0.2.0",
                TARGET,
                insecure_artifact,
                &signature,
                Some(&digest),
            ),
        );
        let installer = Arc::new(MockUpdateInstaller::new());
        let mut updater = Updater::new(
            Some(UpdaterConfig::new(FEED_URL, public_key_b64(&key))),
            "0.1.0",
            TARGET,
            InstallKind::SelfManagedBundle,
            Arc::clone(&transport) as Arc<dyn goodbase_client::Transport>,
        )
        .with_installer(Arc::clone(&installer) as Arc<dyn goodbase_gpui::updater::UpdateInstaller>);

        let err = updater
            .check_for_updates()
            .await
            .expect_err("plain http artifact URL must be rejected");
        assert!(matches!(err, UpdaterError::Manifest(_)));
        assert_eq!(transport.requests().len(), 1);
        assert_eq!(installer.stage_count(), 0);
    }

    {
        let transport = Arc::new(StubTransport::new());
        transport.stub_json(
            HttpMethod::Get,
            insecure_feed,
            manifest_json(
                "0.2.0",
                TARGET,
                insecure_artifact,
                &signature,
                Some(&digest),
            ),
        );
        transport.stub_status(HttpMethod::Get, insecure_artifact, 200, payload.to_vec());
        let installer = Arc::new(MockUpdateInstaller::new());
        let mut updater = Updater::new(
            Some(UpdaterConfig::new(insecure_feed, public_key_b64(&key))),
            "0.1.0",
            TARGET,
            InstallKind::SelfManagedBundle,
            Arc::clone(&transport) as Arc<dyn goodbase_client::Transport>,
        )
        .with_installer(installer)
        .allow_insecure_http_for_tests();

        let status = updater
            .check_for_updates()
            .await
            .expect("explicit test helper permits http://");
        assert_eq!(
            status,
            UpdateStatus::ReadyToRestart {
                version: "0.2.0".to_string(),
            }
        );
    }
}

#[test]
fn crypto_helpers_manifest_schema_and_platform_detection_match_packaging_contract() {
    let key = generate_signing_key();
    let payload = b"manifest-contract-check";
    let pub_b64 = public_key_b64(&key);
    let sig_b64 = sign_b64(&key, payload);
    let digest = sha256_hex(payload);

    assert_eq!(
        canonical_update_signing_payload("0.4.0", "darwin-aarch64", &digest.to_ascii_uppercase()),
        format!("goodbase-update-v1\nversion=0.4.0\ntarget=darwin-aarch64\nsha256={digest}\n")
            .into_bytes()
    );

    assert!(verify_ed25519_signature(&pub_b64, &sig_b64, payload).is_ok());
    assert_eq!(
        verify_ed25519_signature(&BASE64_STANDARD.encode([0u8; 16]), &sig_b64, payload),
        Err(UpdaterError::InvalidSignature)
    );
    assert_eq!(
        verify_ed25519_signature(&pub_b64, &BASE64_STANDARD.encode([0u8; 32]), payload),
        Err(UpdaterError::InvalidSignature)
    );

    assert!(verify_sha256_hex(&digest, payload).is_ok());
    assert!(verify_sha256_hex(&digest.to_ascii_uppercase(), payload).is_ok());
    assert_eq!(
        verify_sha256_hex("", payload),
        Err(UpdaterError::DigestMismatch)
    );
    assert_eq!(
        verify_sha256_hex("zzzz", payload),
        Err(UpdaterError::DigestMismatch)
    );

    let raw_manifest = json!({
        "version": "0.4.0",
        "pub_date": "2026-12-15T12:00:00Z",
        "notes": "Goodbase 0.4.0",
        "platforms": {
            "darwin-aarch64": {
                "url": "https://releases.example.com/v0.4.0/goodbase-desktop-0.4.0-darwin-aarch64.dmg",
                "signature": sig_b64,
                "sha256": digest,
            }
        }
    });
    let parsed: UpdateManifest =
        serde_json::from_value(raw_manifest).expect("parse package.py latest.json schema");
    assert_eq!(parsed.version, "0.4.0");
    assert_eq!(parsed.pub_date.as_deref(), Some("2026-12-15T12:00:00Z"));
    assert_eq!(parsed.notes.as_deref(), Some("Goodbase 0.4.0"));
    assert!(parsed.platforms.contains_key("darwin-aarch64"));

    assert!(!current_platform_target().is_empty());
    assert_eq!(
        detect_install_kind_for(
            "linux-x86_64",
            Some(Path::new("/usr/bin/goodbase-desktop")),
            false,
            false
        ),
        InstallKind::SystemPackageManager
    );
    assert_eq!(
        detect_install_kind_for(
            "linux-x86_64",
            Some(Path::new("/home/alice/Applications/Goodbase.AppImage")),
            true,
            false
        ),
        InstallKind::SelfManagedBundle
    );
    assert_eq!(
        detect_install_kind_for(
            "linux-x86_64",
            Some(Path::new("/home/alice/bin/goodbase-desktop")),
            false,
            true
        ),
        InstallKind::SystemPackageManager
    );
    assert_eq!(
        detect_install_kind_for(
            "darwin-aarch64",
            Some(Path::new(
                "/Applications/Goodbase.app/Contents/MacOS/goodbase-desktop"
            )),
            false,
            false
        ),
        InstallKind::SelfManagedBundle
    );

    assert_eq!(UpdaterConfig::from_optional(None, Some(&pub_b64)), None);
    assert_eq!(
        UpdaterConfig::from_optional(Some(FEED_URL), Some("  ")),
        None
    );
    assert_eq!(
        UpdaterConfig::from_optional(Some(" https://example.com/latest.json "), Some(&pub_b64)),
        Some(UpdaterConfig::new(
            "https://example.com/latest.json",
            &pub_b64
        ))
    );
}

#[tokio::test]
async fn missing_platform_in_manifest_fails_closed_without_staging() {
    let key = generate_signing_key();
    let transport = Arc::new(StubTransport::new());
    transport.stub_json(
        HttpMethod::Get,
        FEED_URL,
        manifest_json("0.2.0", "darwin-aarch64", ARTIFACT_URL, "sig", None),
    );
    let installer = Arc::new(MockUpdateInstaller::new());

    let mut updater = Updater::new(
        Some(UpdaterConfig::new(FEED_URL, public_key_b64(&key))),
        "0.1.0",
        "linux-x86_64",
        InstallKind::SelfManagedBundle,
        Arc::clone(&transport) as Arc<dyn goodbase_client::Transport>,
    )
    .with_installer(Arc::clone(&installer) as Arc<dyn goodbase_gpui::updater::UpdateInstaller>);

    let err = updater
        .check_for_updates()
        .await
        .expect_err("missing target platform must fail");
    assert_eq!(
        err,
        UpdaterError::MissingPlatform("linux-x86_64".to_string())
    );
    assert_eq!(updater.status(), &UpdateStatus::Idle);
    assert_eq!(transport.requests().len(), 1);
    assert_eq!(installer.stage_count(), 0);
}
