// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ efed58f (DouyinParser.kt)

import Foundation
import YunXCore
import YunXEngine

public final class DouyinAdapter: VideoPlatformAdapter, @unchecked Sendable {
    public typealias HeadlessLoader = @Sendable (
        _ url: URL,
        _ userAgent: String,
        _ documentStartScript: String,
        _ readyCheckJs: String,
        _ extractJs: String,
        _ timeoutSeconds: TimeInterval
    ) async throws -> HeadlessWebResult

    public let platform: VideoPlatform = .douyin
    private let httpClient: HTTPClient
    private let headlessLoader: HeadlessLoader?
    private let cachedTtwid = LockedBox("")

    private static let douyinReferer = "https://www.douyin.com/"
    private static let iesReferer = "https://www.iesdouyin.com/"

    public init(httpClient: HTTPClient = .shared, headlessLoader: HeadlessLoader? = nil) {
        self.httpClient = httpClient
        self.headlessLoader = headlessLoader
    }

    public func validateCookie(_ cookie: String) async throws -> String? {
        let trimmed = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : ""
    }

    public func parse(link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        if let webResult = try? await parseViaHeadlessWebView(link: link) {
            return VideoHttpHelper.secureMediaUrls(webResult)
        }
        return VideoHttpHelper.secureMediaUrls(try await parseViaHttpFallback(link: link))
    }

    // MARK: - Primary Headless WebView Route

    private func parseViaHeadlessWebView(link: DetectedVideoLink) async throws -> VideoParseResult {
        let type = pathType(link: link)
        guard let url = URL(string: "https://www.douyin.com/\(type)/\(link.id)") else {
            throw VideoParseError(kind: .unknown, message: "抖音作品地址无效")
        }
        let ua = PlatformHelpers.chromeDesktopUA
        let startJs = """
        try { Object.defineProperty(navigator, 'platform', { get: function () { return 'Win32'; } }); } catch (e) {}
        \(Self.xhrDetailHookJs)
        """

        let webRes: HeadlessWebResult
        if let loader = headlessLoader {
            webRes = try await loader(url, ua, startJs, Self.readyCheckJs, Self.extractJs, 40)
        } else {
            let session = await MainActor.run { HeadlessWebSession() }
            webRes = try await session.loadAndExtract(
                url: url,
                userAgent: ua,
                documentStartScript: startJs,
                readyCheckJs: Self.readyCheckJs,
                extractJs: Self.extractJs,
                timeoutSeconds: 40
            )
        }

        let rawEval = webRes.evalOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawEval.isEmpty,
              let data = rawEval.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw VideoParseError(kind: .unknown, message: "抖音网页提取未返回有效 JSON")
        }
        if let jsErr = payload["error"] as? String, !jsErr.isEmpty {
            throw VideoParseError(kind: .unknown, message: "抖音页面脚本异常：\(jsErr)")
        }

        return try buildFromWebPayload(link: link, payload: payload)
    }

    private func buildFromWebPayload(link: DetectedVideoLink, payload: [String: Any]) throws -> VideoParseResult {
        let title = VideoHttpHelper.optString(payload, "title")
        let desc = VideoHttpHelper.optString(payload, "desc")
        let author = VideoHttpHelper.optString(payload, "author")
        let uid = VideoHttpHelper.optString(payload, "uid")
        let rawTs = PlatformHelpers.jsonInt64(payload["createTime"])
        let timestampSeconds = rawTs > 10_000_000_000 ? rawTs / 1000 : rawTs
        let video = VideoHttpHelper.optString(payload, "video")
        let images = (payload["images"] as? [Any])?.map { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" } ?? []
        let motions = (payload["motions"] as? [Any])?.map { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" } ?? []
        let cover = VideoHttpHelper.optString(payload, "cover")

        let headers = buildMediaHeaders(referer: Self.douyinReferer)
        let base = VideoHttpHelper.fileBase(title: title.isEmpty ? desc : title, platform: platform, id: link.id)

        var medias: [VideoMedia] = []
        if images.contains(where: { !$0.isEmpty }) {
            for (idx, img) in images.enumerated() where !img.isEmpty {
                let motion = idx < motions.count ? motions[idx] : ""
                let ext = motion.isEmpty ? imageExtension(img) : "jpg"
                let fileName = "\(base)_\(idx + 1).\(ext)"
                medias.append(
                    VideoMedia(
                        kind: .image,
                        url: img,
                        fileName: fileName,
                        quality: motion.isEmpty ? "" : "动图",
                        headers: headers,
                        motionUrl: motion
                    )
                )
            }
        } else if !video.isEmpty {
            medias.append(
                VideoMedia(
                    kind: .video,
                    url: video,
                    fileName: "\(base).mp4",
                    headers: headers
                )
            )
        }

        guard !medias.isEmpty else {
            throw VideoParseError(kind: .unknown, message: "未能从抖音详情页提取到视频或图集资源")
        }

        return VideoParseResult(
            platform: platform,
            title: title.isEmpty ? desc : title,
            text: desc.isEmpty ? title : desc,
            author: author,
            authorId: uid,
            coverUrl: cover,
            timestampSeconds: timestampSeconds,
            medias: medias,
            originalUrl: link.url
        )
    }

    // MARK: - HTTP iesdouyin + ttwid + snssdk Range Probe Fallback

    private func parseViaHttpFallback(link: DetectedVideoLink) async throws -> VideoParseResult {
        do {
            let ttwid = try await ensureTtwid(forceRefresh: false)
            return try await fetchViaIesdouyin(link: link, ttwid: ttwid)
        } catch let err as VideoParseError where err.kind == .unknown {
            let ttwid = try await ensureTtwid(forceRefresh: true)
            return try await fetchViaIesdouyin(link: link, ttwid: ttwid)
        }
    }

    private func fetchViaIesdouyin(link: DetectedVideoLink, ttwid: String) async throws -> VideoParseResult {
        let shareUrlStr = buildShareUrl(link: link)
        guard let shareUrl = URL(string: shareUrlStr) else {
            throw VideoParseError(kind: .unknown, message: "抖音分享链接无效")
        }
        var headers: [String: String] = [
            "User-Agent": PlatformHelpers.iphoneUA,
            "Referer": Self.iesReferer
        ]
        if !ttwid.isEmpty {
            headers["Cookie"] = "ttwid=\(ttwid)"
        }
        let html = try await VideoHttpHelper.getText(url: shareUrl, headers: headers, what: "获取抖音分享页", httpClient: httpClient)
        guard let routerJson = PlatformHelpers.extractBalancedJson(after: "window._ROUTER_DATA", in: html)
                ?? VideoHttpHelper.extractInlineJson(html: html, key: "window._ROUTER_DATA", stopAt: "</script>") else {
            throw VideoParseError(kind: .unknown, message: "未在抖音分享页中找到 _ROUTER_DATA")
        }

        let item = try extractVideoData(routerJson: routerJson, expectedId: link.id)
        let desc = VideoHttpHelper.optString(item, "desc")
        let authorObj = item["author"] as? [String: Any]
        let author = VideoHttpHelper.optString(authorObj, "nickname")
        let uid = VideoHttpHelper.optString(authorObj, "uid")
        let rawTs = PlatformHelpers.jsonInt64(item["create_time"])
        let timestampSeconds = rawTs > 10_000_000_000 ? rawTs / 1000 : rawTs
        let mediaHeaders = buildMediaHeaders(referer: shareUrlStr)
        let base = VideoHttpHelper.fileBase(title: desc, platform: platform, id: link.id)

        if let images = item["images"] as? [[String: Any]], !images.isEmpty {
            var medias: [VideoMedia] = []
            for (idx, img) in images.enumerated() {
                if let urlList = img["url_list"] as? [String], let first = urlList.first, !first.isEmpty {
                    let video = img["video"] as? [String: Any]
                    let motion = firstUrlFromNode((video?["play_addr"] ?? video?["playAddr"]) as? [String: Any]) ?? ""
                    let ext = motion.isEmpty ? imageExtension(first) : "jpg"
                    medias.append(
                        VideoMedia(kind: .image, url: first, fileName: "\(base)_\(idx + 1).\(ext)",
                                   quality: motion.isEmpty ? "" : "动图", headers: mediaHeaders, motionUrl: motion)
                    )
                }
            }
            if !medias.isEmpty {
                return VideoParseResult(
                    platform: platform,
                    title: desc,
                    text: desc,
                    author: author,
                    authorId: uid,
                    timestampSeconds: timestampSeconds,
                    medias: medias,
                    originalUrl: link.url
                )
            }
        }

        let videoObj = item["video"] as? [String: Any]
        let playAddr = videoObj?["play_addr"] as? [String: Any]
        let coverUrl = firstUrlFromNode(videoObj?["cover"] as? [String: Any]) ?? ""
        var videoUrl = ""
        var videoSize: Int64 = 0

        if let uri = playAddr.flatMap({ VideoHttpHelper.optString($0, "uri") }), !uri.isEmpty {
            if let probed = await probeBestSnssdkVideo(videoId: uri, headers: mediaHeaders) {
                videoUrl = probed.url
                videoSize = probed.size
            }
        }
        if videoUrl.isEmpty, let fallback = firstUrlFromNode(playAddr) {
            videoUrl = fallback.replacingOccurrences(of: "/playwm/", with: "/play/")
        }
        guard !videoUrl.isEmpty else {
            throw VideoParseError(kind: .unknown, message: "抖音分享页未解析到有效播放地址")
        }

        return VideoParseResult(
            platform: platform,
            title: desc,
            text: desc,
            author: author,
            authorId: uid,
            coverUrl: coverUrl,
            timestampSeconds: timestampSeconds,
            medias: [
                VideoMedia(kind: .video, url: videoUrl, fileName: "\(base).mp4", size: videoSize, headers: mediaHeaders)
            ],
            originalUrl: link.url
        )
    }

    private func probeBestSnssdkVideo(videoId: String, headers: [String: String]) async -> (url: String, size: Int64)? {
        let ratios = ["1080p", "720p", "540p", "360p"]
        var mutHeaders = headers
        mutHeaders["Range"] = "bytes=0-1"
        let probeHeaders = mutHeaders

        return await withTaskGroup(of: (Int, String, Int64)?.self) { group in
            for (idx, ratio) in ratios.enumerated() {
                group.addTask { [httpClient, probeHeaders] in
                    let encodedId = videoId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? videoId
                    guard let url = URL(string: "https://aweme.snssdk.com/aweme/v1/play/?video_id=\(encodedId)&ratio=\(ratio)&line=0") else {
                        return nil
                    }
                    guard let resp = try? await httpClient.get(url, headers: probeHeaders),
                          (200...299).contains(resp.statusCode) else {
                        return nil
                    }
                    let size = Self.extractResponseSize(resp)
                    return (idx, resp.finalURL.absoluteString, size)
                }
            }
            var best: (Int, String, Int64)?
            for await item in group {
                guard let item else { continue }
                if let current = best {
                    if item.2 > current.2 || (item.2 == current.2 && item.0 < current.0) {
                        best = item
                    }
                } else {
                    best = item
                }
            }
            return best.map { ($0.1, $0.2) }
        }
    }

    private func ensureTtwid(forceRefresh: Bool) async throws -> String {
        if !forceRefresh {
            let existing = cachedTtwid.withLock { $0 }
            if !existing.isEmpty { return existing }
        }
        guard let url = URL(string: "https://ttwid.bytedance.com/ttwid/union/register/") else { return "" }
        let payload: [String: Any] = [
            "region": "cn",
            "aid": 1768,
            "needFid": false,
            "service": "www.iesdouyin.com",
            "union": true,
            "fid": ""
        ]
        let resp = try await httpClient.postJson(
            url,
            headers: [
                "User-Agent": PlatformHelpers.iphoneUA,
                "Referer": Self.iesReferer
            ],
            jsonObject: payload
        )
        var ttwid = resp.setCookies.first(where: { $0.name == "ttwid" })?.value ?? ""
        if ttwid.isEmpty,
           let obj = try? resp.jsonObject(),
           let redirectUrlStr = obj["redirect_url"] as? String,
           let cbUrl = URL(string: redirectUrlStr) {
            if let cbResp = try? await httpClient.get(cbUrl, headers: ["User-Agent": PlatformHelpers.iphoneUA]) {
                ttwid = cbResp.setCookies.first(where: { $0.name == "ttwid" })?.value ?? ""
            }
        }
        if !ttwid.isEmpty {
            cachedTtwid.withLock { $0 = ttwid }
        }
        return ttwid
    }

    private func extractVideoData(routerJson: String, expectedId: String) throws -> [String: Any] {
        guard let data = routerJson.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let loaderData = root["loaderData"] as? [String: Any] else {
            throw VideoParseError(kind: .unknown, message: "抖音 _ROUTER_DATA 缺少 loaderData")
        }

        let preferredKeys = ["video_(id)/page", "note_(id)/page"]
        var pageObj: [String: Any]?
        for key in preferredKeys {
            if let candidate = loaderData[key] as? [String: Any], candidate["videoInfoRes"] != nil {
                pageObj = candidate
                break
            }
        }
        if pageObj == nil {
            for (_, v) in loaderData {
                if let candidate = v as? [String: Any], candidate["videoInfoRes"] != nil {
                    pageObj = candidate
                    break
                }
            }
        }

        guard let videoInfoRes = pageObj?["videoInfoRes"] as? [String: Any],
              let itemList = videoInfoRes["item_list"] as? [[String: Any]],
              let first = itemList.first else {
            throw VideoParseError(kind: .notFound, message: "未从抖音 _ROUTER_DATA 中找到作品项 (\(expectedId))")
        }
        return first
    }

    private func pathType(link: DetectedVideoLink) -> String {
        link.url.contains("/note/") ? "note" : "video"
    }

    private func buildShareUrl(link: DetectedVideoLink) -> String {
        "https://www.iesdouyin.com/share/\(pathType(link: link))/\(link.id)/"
    }

    private func buildMediaHeaders(referer: String) -> [String: String] {
        [
            "User-Agent": PlatformHelpers.iphoneUA,
            "Referer": referer
        ]
    }

    private func firstUrlFromNode(_ node: [String: Any]?) -> String? {
        if let list = (node?["url_list"] as? [String]) ?? (node?["urlList"] as? [String]),
           let first = list.first, !first.isEmpty {
            return first
        }
        return nil
    }

    private func imageExtension(_ url: String) -> String {
        let lower = url.lowercased()
        if lower.contains(".webp") { return "webp" }
        if lower.contains(".png") { return "png" }
        return "jpg"
    }

    private static func extractResponseSize(_ resp: HTTPResponse) -> Int64 {
        let cr = resp.header("Content-Range")
        if !cr.isEmpty,
           let last = cr.split(separator: "/").last,
           let total = Int64(last.trimmingCharacters(in: .whitespaces)) {
            return total
        }
        return Int64(resp.header("Content-Length")) ?? 0
    }

    private static let xhrDetailHookJs = """
    (function () {
      try {
        if (window.__yunxDetailHookInstalled) return;
        window.__yunxDetailHookInstalled = true;
        var rawOpen = XMLHttpRequest.prototype.open;
        var rawSend = XMLHttpRequest.prototype.send;
        XMLHttpRequest.prototype.open = function (method, url) {
          try { this.__yunxUrl = String(url || ''); } catch (e) { this.__yunxUrl = ''; }
          return rawOpen.apply(this, arguments);
        };
        XMLHttpRequest.prototype.send = function () {
          var xhr = this;
          try {
            xhr.addEventListener('load', function () {
              try {
                var url = xhr.__yunxUrl || '';
                if (url.indexOf('aweme/v1/web/aweme/detail') < 0) return;
                if (xhr.status !== 200) return;
                var text = '';
                try { text = xhr.responseText || ''; } catch (e) { text = ''; }
                if (!text) {
                  try {
                    var r = xhr.response;
                    if (r) text = (typeof r === 'string') ? r : JSON.stringify(r);
                  } catch (e) { text = ''; }
                }
                if (text) window.__yunxAwemeDetail = text;
              } catch (e) {}
            });
          } catch (e) {}
          return rawSend.apply(this, arguments);
        };
      } catch (e) {}
    })()
    """

    private static let readyCheckJs = """
    (function () {
      var raw = window.__yunxAwemeDetail;
      if (typeof raw === 'string' && raw.length > 0) return 'true';
      var now = Date.now();
      var unique = [];
      var imgs = document.querySelectorAll('img');
      for (var i = 0; i < imgs.length; i++) {
        var src = imgs[i].src || '';
        if (!isWorkImage(src)) continue;
        if (unique.indexOf(src) < 0) unique.push(src);
      }
      if (unique.length > 0) {
        if (!window.__yunxDomFirstSeenAt) {
          window.__yunxDomFirstSeenAt = now;
          window.__yunxDomLastCount = unique.length;
          window.__yunxDomStableSince = now;
        } else if (unique.length !== window.__yunxDomLastCount) {
          window.__yunxDomLastCount = unique.length;
          window.__yunxDomStableSince = now;
        }
        if (now - window.__yunxDomStableSince >= 1500 || now - window.__yunxDomFirstSeenAt >= 8000) {
          return 'true';
        }
      }
      return 'false';
      function isWorkImage(s) {
        if (!s || s.indexOf('douyinpic.com') < 0) return false;
        if (s.indexOf('WEBPC_RELATED') >= 0) return false;
        return s.indexOf('biz_tag=aweme_images') >= 0 || s.indexOf('tplv-dy-aweme-images') >= 0;
      }
    })()
    """

    private static let extractJs = """
    (function () {
      try {
        function firstUrl(node) {
          if (!node) return '';
          var list = node.url_list || node.urlList || null;
          if (list && list.length) return String(list[0] || '');
          return '';
        }
        function motionUrl(item) {
          if (!item || !item.video) return '';
          var v = item.video;
          var direct = firstUrl(v.playAddr) || firstUrl(v.play_addr)
              || firstUrl(v.playApi) || firstUrl(v.play_addr_h264)
              || firstUrl(v.downloadAddr) || firstUrl(v.download_addr);
          if (direct) return direct;
          var list = v.playAddr || v.play_addr || null;
          if (list && list.length) {
            var first = list[0];
            if (first) return String(first.src || first.url || '');
          }
          return '';
        }
        function hookDetail() {
          var raw = window.__yunxAwemeDetail || '';
          if (!raw) return null;
          try {
            var root = JSON.parse(raw);
            return root.aweme_detail || root.awemeDetail || (root.data && root.data.aweme_detail) || null;
          } catch (e) { return null; }
        }
        function readSsrDetail() {
          var node = document.querySelector('#RENDER_DATA');
          if (node && node.textContent) {
            try {
              var app = JSON.parse(decodeURIComponent(node.textContent)).app;
              if (app && app.videoDetail) return app.videoDetail;
            } catch (e) {}
          }
          try {
            var ssr = window.SSR_RENDER_DATA;
            if (ssr && ssr.app && ssr.app.videoDetail) return ssr.app.videoDetail;
          } catch (e) {}
          return null;
        }
        function imagesFrom(node) {
          if (!node || !node.length) return null;
          var list = [], mlist = [];
          for (var i = 0; i < node.length; i++) {
            var item = node[i];
            var u = firstUrl(item);
            if (!u && item.display_image) u = firstUrl(item.display_image);
            if (!u && item.owner_watermark_image) u = firstUrl(item.owner_watermark_image);
            if (u) {
              list.push(u);
              mlist.push(motionUrl(item));
            }
          }
          return list.length ? { images: list, motions: mlist } : null;
        }
        function domMotionUrl(img) {
          var slide = img.closest && img.closest('[class*="dySwiperSlide"], [class*="swiper-slide"]');
          if (!slide) return '';
          var videos = slide.querySelectorAll('video'), fallback = '';
          for (var i = 0; i < videos.length; i++) {
            var v = videos[i], child = v.querySelector('source');
            var src = v.currentSrc || v.src || v.getAttribute('src') ||
                (child && (child.src || child.getAttribute('src'))) || '';
            if (!/^https?:/i.test(src) || src.indexOf('douyinstatic.com') >= 0) continue;
            if (src.indexOf('douyinvod.com') >= 0 && src.indexOf('/video/tos/') >= 0) return src;
            if (!fallback) fallback = src;
          }
          return fallback;
        }
        function domWorkImages() {
          var result = [], motion = [];
          var all = document.querySelectorAll('img');
          for (var i = 0; i < all.length; i++) {
            var src = all[i].src || '';
            if (src.indexOf('douyinpic') < 0 || src.indexOf('WEBPC_RELATED') >= 0) continue;
            var isWork = src.indexOf('biz_tag=aweme_images') >= 0 || src.indexOf('tplv-dy-aweme-images') >= 0;
            if (!isWork) continue;
            var index = result.indexOf(src);
            if (index < 0) {
              result.push(src);
              motion.push(domMotionUrl(all[i]));
            } else if (!motion[index]) {
              motion[index] = domMotionUrl(all[i]);
            }
          }
          return { images: result, motions: motion };
        }
        var hooked = hookDetail();
        var ssr = readSsrDetail();
        var images = [], motions = [];
        var picked = imagesFrom(ssr && ssr.images)
            || imagesFrom(hooked && hooked.images)
            || imagesFrom(hooked && hooked.image_post_info && hooked.image_post_info.images);
        if (picked) {
          images = picked.images;
          motions = picked.motions;
        } else {
          var dom = domWorkImages();
          images = dom.images;
          motions = dom.motions;
        }
        var v = (hooked && hooked.video) || (ssr && ssr.video) || null;
        var video = '';
        if (v) {
          video = firstUrl(v.play_addr) || firstUrl(v.playAddr) || firstUrl(v.play_addr_h264);
          if (!video && v.bit_rate && v.bit_rate.length) {
            for (var i = 0; i < v.bit_rate.length; i++) {
              var candidate = firstUrl(v.bit_rate[i].play_addr);
              if (candidate) { video = candidate; break; }
            }
          }
          video = video.replace('/playwm/', '/play/');
        }
        var d = hooked || ssr;
        var author = '';
        if (d && d.author) author = d.author.nickname || d.author.unique_id || '';
        if (!author && d && d.authorInfo) author = d.authorInfo.nickname || d.authorInfo.nickName || '';
        var uid = '';
        if (d && d.author && d.author.uid) uid = String(d.author.uid);
        if (!uid && d && d.authorInfo && d.authorInfo.uid) uid = String(d.authorInfo.uid);
        var createTime = (d && (d.createTime || d.create_time)) || 0;
        var title = (d && d.desc) || '';
        if (!title) {
          var pageTitle = document.title || '';
          var tail = pageTitle.lastIndexOf(' - 抖音');
          if (tail > 0) pageTitle = pageTitle.substring(0, tail);
          title = pageTitle;
        }
        return JSON.stringify({
          title: title,
          desc: (d && d.desc) || '',
          author: author,
          uid: uid,
          createTime: createTime,
          video: video,
          images: images,
          motions: motions,
          cover: (v && (firstUrl(v.cover) || firstUrl(v.origin_cover))) || ''
        });
      } catch (e) {
        return JSON.stringify({ error: String(e) });
      }
    })()
    """
}
