#[cfg(not(all(target_os = "linux", feature = "runtime-local")))]
pub(super) const HANDLER: Option<super::Handler> = None;

#[cfg(all(target_os = "linux", feature = "runtime-local"))]
pub(super) const HANDLER: Option<super::Handler> = Some(request::run);

#[cfg(all(target_os = "linux", feature = "runtime-local"))]
mod projection;
#[cfg(all(target_os = "linux", feature = "runtime-local"))]
mod render;
#[cfg(all(target_os = "linux", feature = "runtime-local"))]
mod request;
