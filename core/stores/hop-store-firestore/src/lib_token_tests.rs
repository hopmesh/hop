use super::*;
use serde_json::json;

#[test]
fn metadata_remaining_lifetime_controls_reuse() {
    let fetched_at = Instant::now();
    for (seconds, reusable_at, expired_at) in [(1799, 1738, 1740), (3599, 3000, 3540)] {
        let (_, lifetime) = parse_metadata_token(&json!({
            "access_token": "test-token",
            "expires_in": seconds,
        }))
        .unwrap();
        assert!(
            token_is_reusable(
                fetched_at,
                lifetime,
                fetched_at + Duration::from_secs(reusable_at)
            ),
            "token with {seconds} seconds remaining should be reused after {reusable_at} seconds"
        );
        assert!(
            !token_is_reusable(fetched_at, lifetime, fetched_at + Duration::from_secs(expired_at)),
            "token with {seconds} seconds remaining should not be reused after {expired_at} seconds"
        );
    }
}

#[test]
fn invalid_or_short_lifetimes_are_never_reused() {
    let fetched_at = Instant::now();
    for response in [
        json!({"access_token": "test-token"}),
        json!({"access_token": "test-token", "expires_in": "1799"}),
        json!({"access_token": "test-token", "expires_in": 0}),
        json!({"access_token": "test-token", "expires_in": -1}),
    ] {
        let (_, lifetime) = parse_metadata_token(&response).unwrap();
        assert_eq!(lifetime, Duration::ZERO);
        assert!(!token_is_reusable(fetched_at, lifetime, fetched_at));
    }
    for seconds in [1, 59, 60] {
        assert!(!token_is_reusable(
            fetched_at,
            Duration::from_secs(seconds),
            fetched_at,
        ));
    }
}

#[test]
fn metadata_token_is_required() {
    assert!(parse_metadata_token(&json!({"expires_in": 1799})).is_err());
}
