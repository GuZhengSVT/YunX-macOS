// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (GitHubModels.kt / GitHubLinkParser.kt)

import Foundation

public enum GitHubLink: Equatable, Sendable {
    case directFile(url: String, fileName: String)
    case repository(owner: String, repo: String, subPath: String?)
    case account(owner: String)
}

public struct GitHubRepo: Equatable, Sendable {
    public let owner: String
    public let name: String
    public let fullName: String
    public let description: String
    public let defaultBranch: String
    public let stars: Int
    public let forks: Int
    public let isPrivate: Bool
    public let language: String
    public let isFork: Bool
    public let parentFullName: String?

    public init(
        owner: String,
        name: String,
        fullName: String,
        description: String = "",
        defaultBranch: String = "main",
        stars: Int = 0,
        forks: Int = 0,
        isPrivate: Bool = false,
        language: String = "",
        isFork: Bool = false,
        parentFullName: String? = nil
    ) {
        self.owner = owner
        self.name = name
        self.fullName = fullName
        self.description = description
        self.defaultBranch = defaultBranch
        self.stars = stars
        self.forks = forks
        self.isPrivate = isPrivate
        self.language = language
        self.isFork = isFork
        self.parentFullName = parentFullName
    }
}

public struct GitHubTreeEntry: Equatable, Sendable {
    public let path: String
    public let name: String
    public let type: String // "blob" | "tree"
    public let sha: String
    public let size: Int64

    public var isDirectory: Bool { type == "tree" }

    public init(path: String, name: String, type: String, sha: String, size: Int64 = 0) {
        self.path = path
        self.name = name
        self.type = type
        self.sha = sha
        self.size = size
    }
}

public struct GitHubAsset: Equatable, Sendable {
    public let name: String
    public let size: Int64
    public let downloadUrl: String
    public let digest: String

    public init(name: String, size: Int64 = 0, downloadUrl: String, digest: String = "") {
        self.name = name
        self.size = size
        self.downloadUrl = downloadUrl
        self.digest = digest
    }
}

public struct GitHubRelease: Equatable, Sendable {
    public let tagName: String
    public let name: String
    public let publishedAt: String
    public let isPrerelease: Bool
    public let isDraft: Bool
    public let body: String
    public let htmlUrl: String
    public let assets: [GitHubAsset]

    public init(
        tagName: String,
        name: String,
        publishedAt: String = "",
        isPrerelease: Bool = false,
        isDraft: Bool = false,
        body: String = "",
        htmlUrl: String = "",
        assets: [GitHubAsset] = []
    ) {
        self.tagName = tagName
        self.name = name
        self.publishedAt = publishedAt
        self.isPrerelease = isPrerelease
        self.isDraft = isDraft
        self.body = body
        self.htmlUrl = htmlUrl
        self.assets = assets
    }
}
