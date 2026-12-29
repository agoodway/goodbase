// Generated from x-goodbase; do not edit.

import Foundation
import GoodBaseScope
import Kouch
import OpenAPIRuntime

public struct AccountOperations: Sendable {
    private let scope: OperationScope
    private let client: Client
    public var scopeKey: QueryKey { scope.scopeKey }

    public init(serverURL: URL, userID: String, accountID: String, accountSlug: String,
                transport: any ClientTransport, middlewares: [any ClientMiddleware] = []) {
        scope = OperationScope("account", serverURL: serverURL, userID: userID, accountID: accountID, accountSlug: accountSlug)
        client = Client(serverURL: serverURL, configuration: .init(dateTranscoder: PhoenixDates()),
                        transport: transport, middlewares: middlewares + [scope])
    }

    @MainActor
    public func filePresign(_ input: Operations.filePresign.Input) async throws -> Components.Schemas.FilePresignResponse {
        try await client.filePresign(input).created.body.json
    }

    public func notificationIndex(_ input: Operations.notificationIndex.Input) throws -> QueryOptions<Components.Schemas.NotificationListResponse> {
        let key = scope.key("notifications", .string(Operations.notificationIndex.id),
            try scope.argument(input.query.unread),
            try scope.argument(input.query.kind),
            try scope.argument(input.query.limit),
            try scope.argument(input.query.after))
        return QueryOptions(key: key, staleTime: .seconds(30), meta: ["persist": true]) { _ in
            try await client.notificationIndex(input).ok.body.json
        }
    }

    public func notificationIndexNext(_ input: Operations.notificationIndex.Input, after page: Components.Schemas.NotificationListResponse) -> Operations.notificationIndex.Input? {
        guard let cursor = page.nextAfter else { return nil }
        var next = input
        next.query.after = cursor
        return next
    }

    @MainActor
    public func fileConfirm(_ input: Operations.fileConfirm.Input, cache: any QueryInvalidating) async throws -> Components.Schemas.StoredFileResponse {
        let result = try await client.fileConfirm(input).ok.body.json
        await cache.invalidate(scope.key("files"))
        return result
    }

    @MainActor
    public func getAccountOpenApi(_ input: Operations.getAccountOpenApi.Input) async throws -> Components.Schemas.AccountProfileResult {
        try await client.getAccountOpenApi(input).ok.body.json
    }

    @MainActor
    public func serviceAccountSuspend(_ input: Operations.serviceAccountSuspend.Input, cache: any QueryInvalidating) async throws -> Components.Schemas.ServiceAccountResponse {
        let result = try await client.serviceAccountSuspend(input).ok.body.json
        await cache.invalidate(scope.key("service_accounts"))
        return result
    }

    @MainActor
    public func accountSettingsUpdate(_ input: Operations.accountSettingsUpdate.Input, cache: any QueryInvalidating) async throws -> Components.Schemas.AccountSettingsResponse {
        let result = try await client.accountSettingsUpdate(input).ok.body.json
        await cache.invalidate(scope.key("me"))
        return result
    }

    public func meShow(_ input: Operations.meShow.Input) -> QueryOptions<Components.Schemas.MeResponse> {
        let key = scope.key("me", .string(Operations.meShow.id))
        return QueryOptions(key: key, meta: ["persist": true]) { _ in
            try await client.meShow(input).ok.body.json
        }
    }

    public func getAccountUsage(_ input: Operations.getAccountUsage.Input) throws -> QueryOptions<Components.Schemas.AccountProfilePage> {
        let key = scope.key("account_usage", .string(Operations.getAccountUsage.id),
            try scope.argument(input.query.action),
            try scope.argument(input.query.page),
            try scope.argument(input.query.pageSize),
            try scope.argument(input.query.key))
        return QueryOptions(key: key, staleTime: .seconds(0), meta: ["persist": false]) { _ in
            try await client.getAccountUsage(input).ok.body.json
        }
    }

    public func search(_ input: Operations.search.Input) throws -> QueryOptions<Components.Schemas.SearchResponse> {
        let bodyKey: QueryKeyValue = switch input.body {
        case .json(let payload): try scope.argument(payload)
        case nil: .null
        }
        let key = scope.key("search", .string(Operations.search.id),
            bodyKey)
        return QueryOptions(key: key, staleTime: .seconds(0), meta: ["persist": false]) { _ in
            try await client.search(input).ok.body.json
        }
    }

    @MainActor
    public func serviceAccountRevokeCredential(_ input: Operations.serviceAccountRevokeCredential.Input, cache: any QueryInvalidating) async throws -> Components.Schemas.ServiceAccountCredentialResponse {
        let result = try await client.serviceAccountRevokeCredential(input).ok.body.json
        await cache.invalidate(scope.key("service_account_credentials"))
        return result
    }

    @MainActor
    public func preferencesUpdate(_ input: Operations.preferencesUpdate.Input, cache: any QueryInvalidating) async throws -> Components.Schemas.UserPreferencesResponse {
        let result = try await client.preferencesUpdate(input).ok.body.json
        await cache.invalidate(scope.key("me"))
        return result
    }

    @MainActor
    public func fileUrl(_ input: Operations.fileUrl.Input) async throws -> Components.Schemas.FileUrlResponse {
        try await client.fileUrl(input).ok.body.json
    }

    @MainActor
    public func serviceAccountResume(_ input: Operations.serviceAccountResume.Input, cache: any QueryInvalidating) async throws -> Components.Schemas.ServiceAccountResponse {
        let result = try await client.serviceAccountResume(input).ok.body.json
        await cache.invalidate(scope.key("service_accounts"))
        return result
    }

    public func serviceAccountIndex(_ input: Operations.serviceAccountIndex.Input) throws -> QueryOptions<Components.Schemas.ServiceAccountListResponse> {
        let key = scope.key("service_accounts", .string(Operations.serviceAccountIndex.id),
            try scope.argument(input.query.limit),
            try scope.argument(input.query.after))
        return QueryOptions(key: key, meta: ["persist": false]) { _ in
            try await client.serviceAccountIndex(input).ok.body.json
        }
    }

    public func serviceAccountIndexNext(_ input: Operations.serviceAccountIndex.Input, after page: Components.Schemas.ServiceAccountListResponse) -> Operations.serviceAccountIndex.Input? {
        guard let cursor = page.nextAfter else { return nil }
        var next = input
        next.query.after = cursor
        return next
    }

    @MainActor
    public func serviceAccountCreate(_ input: Operations.serviceAccountCreate.Input, cache: any QueryInvalidating) async throws -> Components.Schemas.ServiceAccountResponse {
        let result = try await client.serviceAccountCreate(input).created.body.json
        await cache.invalidate(scope.key("service_accounts"))
        return result
    }

    public func notificationKindIndex(_ input: Operations.notificationKindIndex.Input) -> QueryOptions<Components.Schemas.NotificationKindListResponse> {
        let key = scope.key("notification_kinds", .string(Operations.notificationKindIndex.id))
        return QueryOptions(key: key, meta: ["persist": true]) { _ in
            try await client.notificationKindIndex(input).ok.body.json
        }
    }

    public func serviceAccountCredentials(_ input: Operations.serviceAccountCredentials.Input) throws -> QueryOptions<Components.Schemas.ServiceAccountCredentialListResponse> {
        let key = scope.key("service_account_credentials", .string(Operations.serviceAccountCredentials.id),
            try scope.argument(input.path.id))
        return QueryOptions(key: key, meta: ["persist": false]) { _ in
            try await client.serviceAccountCredentials(input).ok.body.json
        }
    }

    @MainActor
    public func serviceAccountCreateCredential(_ input: Operations.serviceAccountCreateCredential.Input) async throws -> Components.Schemas.ServiceAccountCredentialCreatedResponse {
        try await client.serviceAccountCreateCredential(input).created.body.json
    }

    public func notificationPreferenceShow(_ input: Operations.notificationPreferenceShow.Input) -> QueryOptions<Components.Schemas.NotificationPreferencesResponse> {
        let key = scope.key("notification_preferences", .string(Operations.notificationPreferenceShow.id))
        return QueryOptions(key: key, meta: ["persist": true]) { _ in
            try await client.notificationPreferenceShow(input).ok.body.json
        }
    }

    @MainActor
    public func notificationPreferenceUpdate(_ input: Operations.notificationPreferenceUpdate.Input, cache: any QueryInvalidating) async throws -> Components.Schemas.NotificationPreferencesResponse {
        let result = try await client.notificationPreferenceUpdate(input).ok.body.json
        await cache.invalidate(scope.key("notification_preferences"))
        return result
    }

    @MainActor
    public func notificationRead(_ input: Operations.notificationRead.Input, cache: any QueryInvalidating) async throws -> Components.Schemas.NotificationReadResponse {
        let result = try await client.notificationRead(input).ok.body.json
        await cache.invalidate(scope.key("notifications"))
        return result
    }

    public func getAccountProfile(_ input: Operations.getAccountProfile.Input) throws -> QueryOptions<Components.Schemas.AccountProfilePage> {
        let key = scope.key("account_profile", .string(Operations.getAccountProfile.id),
            try scope.argument(input.query.action),
            try scope.argument(input.query.page),
            try scope.argument(input.query.pageSize),
            try scope.argument(input.query.key))
        return QueryOptions(key: key, staleTime: .seconds(0), meta: ["persist": false]) { _ in
            try await client.getAccountProfile(input).ok.body.json
        }
    }

    public func serviceAccountShow(_ input: Operations.serviceAccountShow.Input) throws -> QueryOptions<Components.Schemas.ServiceAccountResponse> {
        let key = scope.key("service_accounts", .string(Operations.serviceAccountShow.id),
            try scope.argument(input.path.id))
        return QueryOptions(key: key, meta: ["persist": false]) { _ in
            try await client.serviceAccountShow(input).ok.body.json
        }
    }

    @MainActor
    public func serviceAccountUpdate(_ input: Operations.serviceAccountUpdate.Input, cache: any QueryInvalidating) async throws -> Components.Schemas.ServiceAccountResponse {
        let result = try await client.serviceAccountUpdate(input).ok.body.json
        await cache.invalidate(scope.key("service_accounts"))
        return result
    }

    @MainActor
    public func serviceAccountRevoke(_ input: Operations.serviceAccountRevoke.Input, cache: any QueryInvalidating) async throws -> Components.Schemas.ServiceAccountResponse {
        let result = try await client.serviceAccountRevoke(input).ok.body.json
        await cache.invalidate(scope.key("service_accounts"))
        await cache.invalidate(scope.key("service_account_credentials"))
        return result
    }

    public func fileIndex(_ input: Operations.fileIndex.Input) throws -> QueryOptions<Components.Schemas.StoredFileListResponse> {
        let key = scope.key("files", .string(Operations.fileIndex.id),
            try scope.argument(input.query.uploader),
            try scope.argument(input.query.filename),
            try scope.argument(input.query.limit),
            try scope.argument(input.query.after))
        return QueryOptions(key: key, staleTime: .seconds(30), meta: ["persist": true]) { _ in
            try await client.fileIndex(input).ok.body.json
        }
    }

    public func fileIndexNext(_ input: Operations.fileIndex.Input, after page: Components.Schemas.StoredFileListResponse) -> Operations.fileIndex.Input? {
        guard let cursor = page.nextAfter else { return nil }
        var next = input
        next.query.after = cursor
        return next
    }

    @MainActor
    public func fileCreate(_ input: Operations.fileCreate.Input, cache: any QueryInvalidating) async throws -> Components.Schemas.StoredFileResponse {
        let result = try await client.fileCreate(input).created.body.json
        await cache.invalidate(scope.key("files"))
        return result
    }

    @MainActor
    public func fileDelete(_ input: Operations.fileDelete.Input, cache: any QueryInvalidating) async throws -> Void {
        _ = try await client.fileDelete(input).noContent
        await cache.invalidate(scope.key("files"))
    }

    public func fileShow(_ input: Operations.fileShow.Input) throws -> QueryOptions<Components.Schemas.StoredFileResponse> {
        let key = scope.key("files", .string(Operations.fileShow.id),
            try scope.argument(input.path.id))
        return QueryOptions(key: key, meta: ["persist": true]) { _ in
            try await client.fileShow(input).ok.body.json
        }
    }

    @MainActor
    public func serviceAccountUpdatePermissions(_ input: Operations.serviceAccountUpdatePermissions.Input, cache: any QueryInvalidating) async throws -> Components.Schemas.ServiceAccountResponse {
        let result = try await client.serviceAccountUpdatePermissions(input).ok.body.json
        await cache.invalidate(scope.key("service_accounts"))
        return result
    }
}

public struct SuperadminOperations: Sendable {
    private let scope: OperationScope
    private let client: Client
    public var scopeKey: QueryKey { scope.scopeKey }

    public init(serverURL: URL, userID: String,
                transport: any ClientTransport, middlewares: [any ClientMiddleware] = []) {
        scope = OperationScope("superadmin", serverURL: serverURL, userID: userID)
        client = Client(serverURL: serverURL, configuration: .init(dateTranscoder: PhoenixDates()),
                        transport: transport, middlewares: middlewares + [scope])
    }

    public func evaluateAdminFeatureFlag(_ input: Operations.evaluateAdminFeatureFlag.Input) throws -> QueryOptions<Components.Schemas.AdminFeatureFlagEvaluationResponse> {
        let key = scope.key("admin_feature_flags", .string(Operations.evaluateAdminFeatureFlag.id),
            try scope.argument(input.path.name),
            try scope.argument(input.query.account),
            try scope.argument(input.query.user))
        return QueryOptions(key: key, meta: ["persist": false]) { _ in
            try await client.evaluateAdminFeatureFlag(input).ok.body.json
        }
    }

    @MainActor
    public func applyAccountProfileChange(_ input: Operations.applyAccountProfileChange.Input) async throws -> Components.Schemas.AccountProfileResult {
        try await client.applyAccountProfileChange(input).ok.body.json
    }

    public func getAdminSetting(_ input: Operations.getAdminSetting.Input) throws -> QueryOptions<Components.Schemas.AdminSettingResponse> {
        let key = scope.key("admin_settings", .string(Operations.getAdminSetting.id),
            try scope.argument(input.path.key))
        return QueryOptions(key: key, meta: ["persist": false]) { _ in
            try await client.getAdminSetting(input).ok.body.json
        }
    }

    public func listAdminUsers(_ input: Operations.listAdminUsers.Input) throws -> QueryOptions<Components.Schemas.AdminUserListResponse> {
        let key = scope.key("admin_users", .string(Operations.listAdminUsers.id),
            try scope.argument(input.query.search),
            try scope.argument(input.query.limit),
            try scope.argument(input.query.after))
        return QueryOptions(key: key, meta: ["persist": false]) { _ in
            try await client.listAdminUsers(input).ok.body.json
        }
    }

    public func listAdminUsersNext(_ input: Operations.listAdminUsers.Input, after page: Components.Schemas.AdminUserListResponse) -> Operations.listAdminUsers.Input? {
        guard let cursor = page.nextAfter else { return nil }
        var next = input
        next.query.after = cursor
        return next
    }

    @MainActor
    public func setAdminFeatureFlagEnabled(_ input: Operations.setAdminFeatureFlagEnabled.Input, cache: any QueryInvalidating) async throws -> Components.Schemas.AdminFeatureFlagResponse {
        let result = try await client.setAdminFeatureFlagEnabled(input).ok.body.json
        await cache.invalidate(scope.key("admin_feature_flags"))
        return result
    }

    @MainActor
    public func setAdminFeatureFlagRollout(_ input: Operations.setAdminFeatureFlagRollout.Input, cache: any QueryInvalidating) async throws -> Components.Schemas.AdminFeatureFlagResponse {
        let result = try await client.setAdminFeatureFlagRollout(input).ok.body.json
        await cache.invalidate(scope.key("admin_feature_flags"))
        return result
    }

    @MainActor
    public func clearAdminFeatureFlagUser(_ input: Operations.clearAdminFeatureFlagUser.Input, cache: any QueryInvalidating) async throws -> Components.Schemas.AdminFeatureFlagResponse {
        let result = try await client.clearAdminFeatureFlagUser(input).ok.body.json
        await cache.invalidate(scope.key("admin_feature_flags"))
        return result
    }

    @MainActor
    public func setAdminFeatureFlagUser(_ input: Operations.setAdminFeatureFlagUser.Input, cache: any QueryInvalidating) async throws -> Components.Schemas.AdminFeatureFlagResponse {
        let result = try await client.setAdminFeatureFlagUser(input).ok.body.json
        await cache.invalidate(scope.key("admin_feature_flags"))
        return result
    }

    @MainActor
    public func queryAccountProfiles(_ input: Operations.queryAccountProfiles.Input) async throws -> Components.Schemas.AccountProfilePage {
        try await client.queryAccountProfiles(input).ok.body.json
    }

    public func getAdminUser(_ input: Operations.getAdminUser.Input) throws -> QueryOptions<Components.Schemas.AdminUserResponse> {
        let key = scope.key("admin_users", .string(Operations.getAdminUser.id),
            try scope.argument(input.path.idOrEmail))
        return QueryOptions(key: key, meta: ["persist": false]) { _ in
            try await client.getAdminUser(input).ok.body.json
        }
    }

    @MainActor
    public func clearAdminFeatureFlagGroup(_ input: Operations.clearAdminFeatureFlagGroup.Input, cache: any QueryInvalidating) async throws -> Components.Schemas.AdminFeatureFlagResponse {
        let result = try await client.clearAdminFeatureFlagGroup(input).ok.body.json
        await cache.invalidate(scope.key("admin_feature_flags"))
        return result
    }

    @MainActor
    public func setAdminFeatureFlagGroup(_ input: Operations.setAdminFeatureFlagGroup.Input, cache: any QueryInvalidating) async throws -> Components.Schemas.AdminFeatureFlagResponse {
        let result = try await client.setAdminFeatureFlagGroup(input).ok.body.json
        await cache.invalidate(scope.key("admin_feature_flags"))
        return result
    }

    @MainActor
    public func clearAdminFeatureFlagAccount(_ input: Operations.clearAdminFeatureFlagAccount.Input, cache: any QueryInvalidating) async throws -> Components.Schemas.AdminFeatureFlagResponse {
        let result = try await client.clearAdminFeatureFlagAccount(input).ok.body.json
        await cache.invalidate(scope.key("admin_feature_flags"))
        return result
    }

    @MainActor
    public func setAdminFeatureFlagAccount(_ input: Operations.setAdminFeatureFlagAccount.Input, cache: any QueryInvalidating) async throws -> Components.Schemas.AdminFeatureFlagResponse {
        let result = try await client.setAdminFeatureFlagAccount(input).ok.body.json
        await cache.invalidate(scope.key("admin_feature_flags"))
        return result
    }

    public func listAdminFeatureFlags(_ input: Operations.listAdminFeatureFlags.Input) -> QueryOptions<Components.Schemas.AdminFeatureFlagListResponse> {
        let key = scope.key("admin_feature_flags", .string(Operations.listAdminFeatureFlags.id))
        return QueryOptions(key: key, meta: ["persist": false]) { _ in
            try await client.listAdminFeatureFlags(input).ok.body.json
        }
    }

    @MainActor
    public func createAdminFeatureFlag(_ input: Operations.createAdminFeatureFlag.Input, cache: any QueryInvalidating) async throws -> Components.Schemas.AdminFeatureFlagResponse {
        let result = try await client.createAdminFeatureFlag(input).created.body.json
        await cache.invalidate(scope.key("admin_feature_flags"))
        return result
    }

    @MainActor
    public func deleteAdminFeatureFlag(_ input: Operations.deleteAdminFeatureFlag.Input, cache: any QueryInvalidating) async throws -> Void {
        _ = try await client.deleteAdminFeatureFlag(input).noContent
        await cache.invalidate(scope.key("admin_feature_flags"))
    }

    public func getAdminFeatureFlag(_ input: Operations.getAdminFeatureFlag.Input) throws -> QueryOptions<Components.Schemas.AdminFeatureFlagResponse> {
        let key = scope.key("admin_feature_flags", .string(Operations.getAdminFeatureFlag.id),
            try scope.argument(input.path.name))
        return QueryOptions(key: key, meta: ["persist": false]) { _ in
            try await client.getAdminFeatureFlag(input).ok.body.json
        }
    }

    @MainActor
    public func updateAdminFeatureFlag(_ input: Operations.updateAdminFeatureFlag.Input, cache: any QueryInvalidating) async throws -> Components.Schemas.AdminFeatureFlagResponse {
        let result = try await client.updateAdminFeatureFlag(input).ok.body.json
        await cache.invalidate(scope.key("admin_feature_flags"))
        return result
    }

    public func listAdminFeatureFlagGroups(_ input: Operations.listAdminFeatureFlagGroups.Input) -> QueryOptions<Components.Schemas.AdminFeatureFlagGroupListResponse> {
        let key = scope.key("admin_feature_flag_groups", .string(Operations.listAdminFeatureFlagGroups.id))
        return QueryOptions(key: key, meta: ["persist": false]) { _ in
            try await client.listAdminFeatureFlagGroups(input).ok.body.json
        }
    }

    public func listAdminSettings(_ input: Operations.listAdminSettings.Input) throws -> QueryOptions<Components.Schemas.AdminSettingListResponse> {
        let key = scope.key("admin_settings", .string(Operations.listAdminSettings.id),
            try scope.argument(input.query.source))
        return QueryOptions(key: key, meta: ["persist": false]) { _ in
            try await client.listAdminSettings(input).ok.body.json
        }
    }

    @MainActor
    public func updateAdminSettings(_ input: Operations.updateAdminSettings.Input, cache: any QueryInvalidating) async throws -> Components.Schemas.AdminSettingsUpdateResponse {
        let result = try await client.updateAdminSettings(input).ok.body.json
        await cache.invalidate(scope.key("admin_settings"))
        return result
    }

    @MainActor
    public func previewAccountProfileChange(_ input: Operations.previewAccountProfileChange.Input) async throws -> Components.Schemas.AccountProfilePreview {
        try await client.previewAccountProfileChange(input).ok.body.json
    }
}

public struct UserOperations: Sendable {
    private let scope: OperationScope
    private let client: Client
    public var scopeKey: QueryKey { scope.scopeKey }

    public init(serverURL: URL, userID: String,
                transport: any ClientTransport, middlewares: [any ClientMiddleware] = []) {
        scope = OperationScope("user", serverURL: serverURL, userID: userID)
        client = Client(serverURL: serverURL, configuration: .init(dateTranscoder: PhoenixDates()),
                        transport: transport, middlewares: middlewares + [scope])
    }

    @MainActor
    public func unregisterPushDevice(_ input: Operations.unregisterPushDevice.Input) async throws -> Void {
        _ = try await client.unregisterPushDevice(input).noContent
    }

    @MainActor
    public func registerPushDevice(_ input: Operations.registerPushDevice.Input) async throws -> Void {
        _ = try await client.registerPushDevice(input).noContent
    }

    @MainActor
    public func socketTokenCreate(_ input: Operations.socketTokenCreate.Input) async throws -> Components.Schemas.SocketTokenResponse {
        try await client.socketTokenCreate(input).ok.body.json
    }

    public func accountIndex(_ input: Operations.accountIndex.Input) -> QueryOptions<Components.Schemas.AccountListResponse> {
        let key = scope.key("accounts", .string(Operations.accountIndex.id))
        return QueryOptions(key: key, meta: ["persist": true]) { _ in
            try await client.accountIndex(input).ok.body.json
        }
    }
}
