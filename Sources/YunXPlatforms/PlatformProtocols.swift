// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import Foundation
import YunXCore
import YunXEngine

public struct CloudShareCreateRequest: Sendable {
    public let files: [ShareFile]
    public let title: String
    public let passcode: String
    public let expiredType: Int

    public init(files: [ShareFile], title: String, passcode: String, expiredType: Int) {
        self.files = files
        self.title = title
        self.passcode = passcode
        self.expiredType = expiredType
    }
}

/// 10 家云盘平台统一协议适配器
public protocol CloudDriveAdapter: Sendable {
    var platform: CloudPlatform { get }
    var rootFolderId: String { get }
    var supportsGuestBrowse: Bool { get }
    var supportsGuestDownload: Bool { get }
    var supportsSaveToCloud: Bool { get }
    var supportsCreateShare: Bool { get }
    var supportsMoveFolder: Bool { get }
    var supportsQuota: Bool { get }
    var batchShareSupportsMultiple: Bool { get }
    var passcodeMode: PasscodeMode { get }
    var expireOptions: [Int] { get }
    var supportsMultiSourceDownload: Bool { get }

    func validateCredentials(_ creds: CloudAccountCredentials) async throws -> String
    func refreshIfNeeded(_ account: CloudAccountRecord) async throws -> CloudAccountRecord

    func createShareSession(shareId: String, passcode: String, account: CloudAccountRecord?) async throws -> ShareSession
    func listShareFiles(session: ShareSession, dirId: String, account: CloudAccountRecord?) async throws -> [ShareFile]
    func getShareDownloadLink(
        session: ShareSession,
        file: ShareFile,
        account: CloudAccountRecord?,
        preferNoSave: Bool
    ) async throws -> DownloadLink
    func cleanupTempObject(remoteObjectId: String, account: CloudAccountRecord) async -> RemoteCleanupOutcome
    func saveFromShare(session: ShareSession, files: [ShareFile], targetDirId: String, account: CloudAccountRecord) async throws

    func listPersonalFiles(dirId: String, account: CloudAccountRecord) async throws -> [ShareFile]
    func getPersonalDownloadLink(file: ShareFile, account: CloudAccountRecord) async throws -> DownloadLink
    func getQuota(account: CloudAccountRecord) async throws -> QuotaInfo
    func createFolder(name: String, parentId: String, account: CloudAccountRecord) async throws -> String
    func rename(file: ShareFile, newName: String, account: CloudAccountRecord) async throws
    func move(files: [ShareFile], targetDirId: String, account: CloudAccountRecord) async throws
    func delete(files: [ShareFile], account: CloudAccountRecord) async throws
    func createShare(request: CloudShareCreateRequest, account: CloudAccountRecord) async throws -> ShareInfo
    func upload(file: UploadSource, io: UploadIo, parentId: String, account: CloudAccountRecord) async throws

    func downloadHeaders(link: DownloadLink, account: CloudAccountRecord?) -> [String: String]
}

public extension CloudDriveAdapter {
    var supportsMultiSourceDownload: Bool { false }
    var supportsQuota: Bool { true }
    var supportsMoveFolder: Bool { true }
    var batchShareSupportsMultiple: Bool { true }
    var expireOptions: [Int] { ShareExpire.defaultOptions }

    func refreshIfNeeded(_ account: CloudAccountRecord) async throws -> CloudAccountRecord {
        account
    }

    func cleanupTempObject(remoteObjectId: String, account: CloudAccountRecord) async -> RemoteCleanupOutcome {
        .alreadyGone
    }
}

/// 7 家视频与图集平台统一适配器
public protocol VideoPlatformAdapter: Sendable {
    var platform: VideoPlatform { get }
    func parse(link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult
    func validateCookie(_ cookie: String) async throws -> String?
}
