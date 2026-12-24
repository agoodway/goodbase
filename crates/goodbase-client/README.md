# goodbase-client

Async Rust client for the Goodbase `/api/v1` JSON API.

```rust
use goodbase_client::{ApiError, Client};

async fn print_files(token: String) -> Result<(), ApiError> {
    let client = Client::reqwest("https://app.example.com")?.with_static_token(token);
    let account = client.for_account("acme");

    for file in account.files().list().await? {
        println!("{file:?}");
    }
    Ok(())
}
```

Use `for_account(slug)` with a user's OAuth token. Use `for_bound_account()` with a
service account credential, which belongs to one account. `AccountClient` also has
`get_json`, `post_json`, `patch_json`, `put_json`, and `delete` for your product's own
routes.

To refresh expired tokens, supply a `TokenProvider` and a `TokenRefresher`. The client
refreshes once for concurrent 401 responses and retries each request once.

The default `reqwest` feature provides the HTTP transport. Disable default features to
implement `Transport` yourself. `StubTransport` returns canned responses in tests.

See the [JSON API guide](https://github.com/agoodway/goodbase/blob/main/docs/clients/json-api.md)
for authentication and scopes.
