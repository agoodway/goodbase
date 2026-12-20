# GoodBase Swift SDK

Official SwiftPM SDK for GoodBase (`agoodway/goodbase-swift`), mirrored from `sdks/swift/` in `agoodway/goodbase`.

## Products

- `GoodBaseAPI` — Generated OpenAPI types, client, and scoped operation helpers for upstream GoodBase API routes.
- `GoodBaseScope` — Public `Sendable` operation scoping, `PhoenixDates` transcoder, and query invalidation primitives shared by `GoodBaseAPI`, product `ProductAPI`, and plugin SwiftPM targets.
- `GoodBaseMobile` — OAuth 2.1 + PKCE sign-in, deep linking, Phoenix Channels realtime, and plugin discovery/registry primitives for iOS 18+ / macOS 15+.

## Requirements

- Swift 6.2+
- iOS 18.0+ / macOS 15.0+

## Swift OpenAPI Generator Plugin Approval

In headless CI builds, pass the plugin trust flags:

```bash
swift test --disable-sandbox
# or with xcodebuild:
xcodebuild -skipPackagePluginValidation ...
```
