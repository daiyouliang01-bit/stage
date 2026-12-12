use macstage_core::pbt::{check_property, shrink_vec};
use macstage_core::quota::LocalQuotaParser;
use serde_json::json;

#[test]
fn active_account_skips_blank_entries_and_respects_source_priority() {
    check_property(
        "Newest usable timeline entry, then Google, then matching account",
        384,
        0xAC71,
        |rng| {
            (0..rng.gen_range_usize(0, 9))
                .map(|_| rng.gen_unicode_string(9))
                .collect::<Vec<_>>()
        },
        |names| shrink_vec(names, |_| Vec::new()),
        |names| {
            let timeline = names
                .iter()
                .map(|name| json!({"email": name}))
                .collect::<Vec<_>>();
            let bytes = serde_json::to_vec(&timeline).unwrap();
            let latest = names.iter().rev().map(|s| s.trim()).find(|s| !s.is_empty());
            let accounts = br#"{"activeId":"x","accounts":[{"id":"y","email":"wrong"},{"id":"x","email":" "},{"id":"x","email":" local "}]}"#;
            for (google, fallback) in [(r#"{"active":" google "}"#, "google"), ("{", "local")] {
                let result = LocalQuotaParser::parse_antigravity_active_email(
                    Some(&bytes),
                    Some(google.as_bytes()),
                    Some(accounts),
                );
                if result.as_deref() != Some(latest.unwrap_or(fallback)) {
                    return Err(format!("unexpected choice {result:?} for {google}"));
                }
            }
            Ok(())
        },
    );
}
