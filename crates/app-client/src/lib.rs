//! Product-owned API client extensions built on top of [`goodbase_client`].
//!
//! Downstream products can add custom `/api/v1` endpoints by defining an
//! extension trait on [`goodbase_client::AccountClient`] using its typed JSON
//! helpers (`get_json`, `post_json`, `patch_json`, `put_json`, and `delete`),
//! which automatically handle Bearer auth, single-flight 401 refresh, error
//! parsing, and `X-Goodbase-Account` scoping:
//!
//! ```
//! use goodbase_client::{AccountClient, ApiError, BoxFuture, DataEnvelope};
//! use serde::{Deserialize, Serialize};
//!
//! #[derive(Debug, Deserialize, PartialEq, Eq)]
//! pub struct Widget {
//!     pub id: String,
//!     pub name: String,
//! }
//!
//! #[derive(Debug, Serialize)]
//! pub struct WidgetInput<'a> {
//!     pub name: &'a str,
//! }
//!
//! pub trait WidgetsExt {
//!     fn list_widgets(&self) -> BoxFuture<'_, Result<Vec<Widget>, ApiError>>;
//!     fn create_widget<'a>(&'a self, name: &'a str) -> BoxFuture<'a, Result<Widget, ApiError>>;
//!     fn rename_widget<'a>(
//!         &'a self,
//!         id: &'a str,
//!         name: &'a str,
//!     ) -> BoxFuture<'a, Result<Widget, ApiError>>;
//!     fn delete_widget<'a>(&'a self, id: &'a str) -> BoxFuture<'a, Result<(), ApiError>>;
//! }
//!
//! impl WidgetsExt for AccountClient {
//!     fn list_widgets(&self) -> BoxFuture<'_, Result<Vec<Widget>, ApiError>> {
//!         Box::pin(async move {
//!             let envelope: DataEnvelope<Vec<Widget>> = self.get_json("/api/v1/widgets").await?;
//!             Ok(envelope.data)
//!         })
//!     }
//!
//!     fn create_widget<'a>(&'a self, name: &'a str) -> BoxFuture<'a, Result<Widget, ApiError>> {
//!         Box::pin(async move {
//!             let envelope: DataEnvelope<Widget> = self
//!                 .post_json("/api/v1/widgets", &WidgetInput { name })
//!                 .await?;
//!             Ok(envelope.data)
//!         })
//!     }
//!
//!     fn rename_widget<'a>(
//!         &'a self,
//!         id: &'a str,
//!         name: &'a str,
//!     ) -> BoxFuture<'a, Result<Widget, ApiError>> {
//!         Box::pin(async move {
//!             let path = format!("/api/v1/widgets/{id}");
//!             let envelope: DataEnvelope<Widget> = self
//!                 .patch_json(&path, &WidgetInput { name })
//!                 .await?;
//!             Ok(envelope.data)
//!         })
//!     }
//!
//!     fn delete_widget<'a>(&'a self, id: &'a str) -> BoxFuture<'a, Result<(), ApiError>> {
//!         Box::pin(async move {
//!             let path = format!("/api/v1/widgets/{id}");
//!             self.delete(&path).await
//!         })
//!     }
//! }
//! ```

pub use goodbase_client;

pub mod generated;
