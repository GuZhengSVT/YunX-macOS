import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import YunXCore
@testable import YunXEngine

final class PoliciesAndMediaTests: XCTestCase {

    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yunx_media_\(name)_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 生成极简真实 H.264 视频轨 (.mp4) 用于验证 AVAssetReader/AVAssetWriter 无损合轨
    private func createSyntheticH264Video(at url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 64,
            AVVideoHeightKey: 64
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 64,
                kCVPixelBufferHeightKey as String: 64
            ]
        )
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        let queue = DispatchQueue(label: "test.synth.video")
        let wBox = UncheckedSendable(writer)
        let iBox = UncheckedSendable(input)
        let aBox = UncheckedSendable(adaptor)
        let frameBox = LockedBox(0)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            iBox.value.requestMediaDataWhenReady(on: queue) {
                while iBox.value.isReadyForMoreMediaData {
                    let currentFrame = frameBox.withLock { f -> Int in
                        let cur = f
                        f += 1
                        return cur
                    }
                    if currentFrame >= 15 {
                        iBox.value.markAsFinished()
                        wBox.value.finishWriting { cont.resume() }
                        return
                    }
                    var pb: CVPixelBuffer?
                    CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &pb)
                    if let pb {
                        let pts = CMTime(value: Int64(currentFrame), timescale: 30)
                        aBox.value.append(pb, withPresentationTime: pts)
                    }
                }
            }
        }
        XCTAssertEqual(writer.status, .completed)
    }

    /// 生成极简真实 AAC 音频轨 (.m4a)
    private func createSyntheticAACAudio(at url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 64000
        ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        var asbd = AudioStreamBasicDescription(
            mSampleRate: 44100,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var fmt: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fmt)

        let queue = DispatchQueue(label: "test.synth.audio")
        let wBox = UncheckedSendable(writer)
        let iBox = UncheckedSendable(input)
        let fmtBox = UncheckedSendable(fmt)
        let sentBox = LockedBox(0)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            iBox.value.requestMediaDataWhenReady(on: queue) {
                while iBox.value.isReadyForMoreMediaData {
                    let sent = sentBox.withLock { s -> Int in
                        let cur = s
                        s += 1
                        return cur
                    }
                    if sent >= 20 {
                        iBox.value.markAsFinished()
                        wBox.value.finishWriting { cont.resume() }
                        return
                    }
                    let frameCount = 1024
                    let byteSize = frameCount * 2
                    var blockBuf: CMBlockBuffer?
                    CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: byteSize, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: byteSize, flags: 0, blockBufferOut: &blockBuf)
                    if let blockBuf, let fmt = fmtBox.value {
                        CMBlockBufferFillDataBytes(with: 0, blockBuffer: blockBuf, offsetIntoDestination: 0, dataLength: byteSize)
                        var sbuf: CMSampleBuffer?
                        let pts = CMTime(value: Int64(sent * frameCount), timescale: 44100)
                        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                            allocator: nil,
                            dataBuffer: blockBuf,
                            formatDescription: fmt,
                            sampleCount: frameCount,
                            presentationTimeStamp: pts,
                            packetDescriptions: nil,
                            sampleBufferOut: &sbuf
                        )
                        if let sbuf {
                            iBox.value.append(sbuf)
                        }
                    }
                }
            }
        }
        XCTAssertEqual(writer.status, .completed)
    }

    func testDashPreviewRelaysBothTracksAndReleasesSession() async throws {
        let dir = try makeTempDir("preview")
        defer { try? FileManager.default.removeItem(at: dir) }
        let video = dir.appendingPathComponent("sample.mp4")
        let audio = dir.appendingPathComponent("sample.m4a")
        try await createSyntheticH264Video(at: video)
        try await createSyntheticAACAudio(at: audio)
        let v = LocalLoopbackHTTPServer(payload: try Data(contentsOf: video))
        let a = LocalLoopbackHTTPServer(payload: try Data(contentsOf: audio))
        let vPort = try await v.start()
        defer { v.stop() }
        let aPort = try await a.start()
        defer { a.stop() }
        let proxy = LocalMediaProxy()
        defer { proxy.stop() }
        let entry = ProxyMediaEntry(url: "http://127.0.0.1:\(vPort)/video.m4s",
                                    headers: ["Referer": "https://video.test/"], mimeTypeHint: "video/mp4",
                                    audioUrl: "http://127.0.0.1:\(aPort)/audio.m4s",
                                    audioHeaders: ["Referer": "https://audio.test/"])
        let url = try await proxy.register(entry)
        let composition = try await DashMuxer.previewComposition(videoURL: url)
        let videoTracks = try await composition.loadTracks(withMediaType: .video)
        let audioTracks = try await composition.loadTracks(withMediaType: .audio)
        XCTAssertEqual(videoTracks.count, 1)
        XCTAssertEqual(audioTracks.count, 1)
        XCTAssertEqual(v.lastHeaders.get()["referer"], "https://video.test/")
        XCTAssertEqual(a.lastHeaders.get()["referer"], "https://audio.test/")
        proxy.unregister(url)
        let response = try await HTTPClient.shared.get(url)
        XCTAssertEqual(response.statusCode, 404)
    }

    func testMediaDirectoriesPreservePairsAndCustomLocation() throws {
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "YunX.test.\(UUID())")!)
        let downloads = settings.downloadDirectoryURL
        XCTAssertEqual(settings.downloadDirectory(for: "folder/a.png"), downloads)
        settings.sortMediaByType = true
        XCTAssertEqual(settings.activeDownloadDirectories.count, 4)
        for (name, root) in [("folder/a.JPG", FileManager.SearchPathDirectory.picturesDirectory),
                             ("video.mp4", .moviesDirectory), ("music.m4a", .musicDirectory)] {
            let base = try XCTUnwrap(FileManager.default.urls(for: root, in: .userDomainMask).first)
            XCTAssertEqual(settings.downloadDirectory(for: name), base.appendingPathComponent("YunX", isDirectory: true))
        }
        XCTAssertEqual(settings.downloadDirectory(for: "live.jpg", paired: true), downloads)
        XCTAssertEqual(settings.downloadDirectory(for: "notes.md"), downloads)
        let custom = try makeTempDir("custom")
        defer { try? FileManager.default.removeItem(at: custom) }
        settings.setDownloadDirectory(custom)
        XCTAssertEqual(settings.activeDownloadDirectories, [custom])
        XCTAssertEqual(settings.downloadDirectory(for: "folder/a.png"), custom)
    }

    func testDashMuxerAndAudioExtractor() async throws {
        let dir = try makeTempDir("mux")
        defer { try? FileManager.default.removeItem(at: dir) }

        let videoURL = dir.appendingPathComponent("video.mp4")
        let audioURL = dir.appendingPathComponent("audio.m4a")
        let muxedURL = dir.appendingPathComponent("muxed.mp4")
        let extractedURL = dir.appendingPathComponent("extracted.m4a")

        try await createSyntheticH264Video(at: videoURL)
        try await createSyntheticAACAudio(at: audioURL)

        let muxedOk = try await DashMuxer.mux(videoURL: videoURL, audioURL: audioURL, outputURL: muxedURL)
        XCTAssertTrue(muxedOk)

        let muxAsset = AVURLAsset(url: muxedURL)
        let vTracks = try await muxAsset.loadTracks(withMediaType: .video)
        let aTracks = try await muxAsset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(vTracks.count, 1)
        XCTAssertEqual(aTracks.count, 1)

        // 验证 AudioExtractor 从混合 MP4 中无损抽取音频
        let extOk = try await AudioExtractor.extract(inputURL: muxedURL, outputURL: extractedURL)
        XCTAssertTrue(extOk)
        let extAsset = AVURLAsset(url: extractedURL)
        let extAudio = try await extAsset.loadTracks(withMediaType: .audio)
        let extVideo = try await extAsset.loadTracks(withMediaType: .video)
        XCTAssertEqual(extAudio.count, 1)
        XCTAssertEqual(extVideo.count, 0)
    }

    func testMotionPhotoWriterWithPngConversion() throws {
        let dir = try makeTempDir("motion")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 生成一张 PNG（模拟抖音 WebP/非 JPEG 静图）
        let pngURL = dir.appendingPathComponent("still.png")
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        let cg = ctx.makeImage()!
        let dest = CGImageDestinationCreateWithURL(pngURL as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, cg, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))

        let motionURL = dir.appendingPathComponent("motion.mp4")
        let fakeMp4 = Data("FAKE_MP4_PAYLOAD_1234567890".utf8)
        try fakeMp4.write(to: motionURL)

        let outURL = dir.appendingPathComponent("final_motion.jpg")
        XCTAssertTrue(MotionPhotoWriter.write(stillURL: pngURL, motionURL: motionURL, outputURL: outURL))

        let outData = try Data(contentsOf: outURL)
        XCTAssertEqual(outData[0], 0xFF)
        XCTAssertEqual(outData[1], 0xD8)
        XCTAssertTrue(outData.suffix(fakeMp4.count) == fakeMp4)
        let ascii = String(decoding: outData, as: UTF8.self)
        XCTAssertTrue(ascii.contains("GCamera:MotionPhoto=\"1\""))
        XCTAssertTrue(ascii.contains("oplus_8388608"))

        let pair = try DownloadSaver.prepareDestination(baseDir: dir, relativeFileName: "live.jpg")
        let stagedVideo = pair.stagingURL.appendingPathExtension("mp4")
        try MotionPhotoWriter.writeVivoPair(stillURL: pngURL, motionURL: motionURL, imageOutput: pair.stagingURL, videoOutput: stagedVideo)
        let oldVideo = dir.appendingPathComponent("live.mp4")
        try Data([0x11]).write(to: oldVideo)
        let saved = try pair.commitPair(video: stagedVideo)
        XCTAssertEqual(saved.image.deletingPathExtension(), saved.video.deletingPathExtension())
        XCTAssertEqual(try Data(contentsOf: oldVideo), Data([0x11]))
        let jpg = try Data(contentsOf: saved.image)
        let mp4 = try Data(contentsOf: saved.video)
        XCTAssertTrue(jpg.starts(with: [0xff, 0xd8]))
        XCTAssertTrue(mp4.starts(with: fakeMp4))
        XCTAssertEqual(jpg.suffix(58), mp4.suffix(58))
        XCTAssertEqual(String(decoding: jpg.suffix(58).prefix(11), as: UTF8.self), "cameralbum!")
        XCTAssertTrue(String(decoding: mp4, as: UTF8.self).contains("uuidvivoMediaExtInfo"))
        let missing = try DownloadSaver.prepareDestination(baseDir: dir, relativeFileName: "incomplete.jpg")
        try jpg.write(to: missing.stagingURL)
        XCTAssertThrowsError(try missing.commitPair(video: stagedVideo))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.finalURL.path))
    }

    func testRemoveMotionPairTogether() async throws {
        let dir = try makeTempDir("pair")
        defer { try? FileManager.default.removeItem(at: dir) }
        let image = dir.appendingPathComponent("photo.jpg")
        let video = dir.appendingPathComponent("photo.mp4")
        for url in [image, video] { try Data([1]).write(to: url) }
        let db = try YunXDatabase(path: ":memory:")
        let id = try db.insertTask(DownloadTaskRecord(url: "sample", fileName: "photo.jpg", status: .completed,
                                                     savePath: image.path, companionPath: video.path))
        XCTAssertEqual(try db.fetchTaskSummaries().first?.savedURLs.map(\.path), [image.path, video.path])
        let manager = DownloadManager(database: db, settings: SettingsStore(), cacheBaseURL: dir)
        await manager.remove(taskId: id, deleteLocalFile: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: image.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: video.path))
    }

    func testMPEGTSAudioDemuxer() throws {
        let dir = try makeTempDir("ts")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 构造合法 3-packet TS (PAT + PMT + PES ADTS AAC)
        var ts = Data()
        // Packet 0: PAT (PID 0x0000, PUSI=1) -> Program 1 -> PMT PID 0x0100
        var pat = [UInt8](repeating: 0xFF, count: 188)
        pat[0] = 0x47; pat[1] = 0x40; pat[2] = 0x00; pat[3] = 0x10
        pat[4] = 0x00 // pointer field
        pat[5] = 0x00 // table_id PAT
        pat[6] = 0xB0; pat[7] = 0x0D
        pat[8] = 0x00; pat[9] = 0x01; pat[10] = 0xC1; pat[11] = 0x00; pat[12] = 0x00
        pat[13] = 0x00; pat[14] = 0x01; pat[15] = 0xE1; pat[16] = 0x00 // prog 1 -> PID 0x0100
        ts.append(contentsOf: pat)

        // Packet 1: PMT (PID 0x0100, PUSI=1) -> Stream 0x0F (ADTS AAC) PID 0x0101
        var pmt = [UInt8](repeating: 0xFF, count: 188)
        pmt[0] = 0x47; pmt[1] = 0x41; pmt[2] = 0x00; pmt[3] = 0x10
        pmt[4] = 0x00
        pmt[5] = 0x02 // table_id PMT
        pmt[6] = 0xB0; pmt[7] = 0x12
        pmt[15] = 0x00; pmt[16] = 0x00 // program_info_length = 0
        pmt[17] = 0x0F // stream_type = AAC ADTS
        pmt[18] = 0xE1; pmt[19] = 0x01 // elementary_PID = 0x0101
        pmt[20] = 0x00; pmt[21] = 0x00 // ES_info_length = 0
        ts.append(contentsOf: pmt)

        // Packet 2: PES Audio (PID 0x0101, PUSI=1)
        var pes = [UInt8](repeating: 0xFF, count: 188)
        pes[0] = 0x47; pes[1] = 0x41; pes[2] = 0x01; pes[3] = 0x10
        pes[4] = 0x00; pes[5] = 0x00; pes[6] = 0x01; pes[7] = 0xC0 // PES start
        pes[12] = 0x00 // header_data_length = 0
        let adtsPayload: [UInt8] = [0xFF, 0xF1, 0x50, 0x80, 0x01, 0x7F, 0xFC]
        for (idx, b) in adtsPayload.enumerated() { pes[13 + idx] = b }
        ts.append(contentsOf: pes)

        let tsURL = dir.appendingPathComponent("sample.ts")
        let aacURL = dir.appendingPathComponent("out.aac")
        try ts.write(to: tsURL)
        XCTAssertTrue(MPEGTSAudioDemuxer.isMPEGTS(tsURL))
        XCTAssertTrue(try MPEGTSAudioDemuxer.extractAAC(from: tsURL, to: aacURL))
        let out = try Data(contentsOf: aacURL)
        XCTAssertTrue(out.starts(with: Data(adtsPayload)))
    }

    func testTempTransferCoordinatorRecoveryMatrix() async throws {
        let db = try YunXDatabase(path: ":memory:")
        let secrets = InMemorySecretStore()
        let accountStore = AccountStore(database: db, secretStore: secrets)
        let coordinator = TempTransferCoordinator(database: db, accountStore: accountStore)

        let quarkAccount = try accountStore.saveCloudAccount(
            platform: .quark,
            credentials: CloudAccountCredentials(cookie: "__pus=1; __puus=ok"),
            nickname: "夸克测试"
        )
        let quarkFp = try accountStore.accountFingerprint(platform: .quark, id: quarkAccount.id)!

        // 1. 已完成任务重启后自动补清
        let t1 = try db.insertTask(DownloadTaskRecord(url: "https://a.com/1", fileName: "1.zip", status: .completed))
        let id1 = try coordinator.registerPreparing(platform: .quark, accountId: quarkAccount.id, accountFingerprint: quarkFp, operationId: "op1", displayName: "1.zip", ownership: .yunxTemp, cleanupTiming: .afterDownload)
        try coordinator.attachRemoteObject(id: id1, remoteObjectId: "fid_completed", taskId: t1, usageState: .activeDownload)

        // 2. 用户已删除任务重启后自动补清
        let t2 = try db.insertTask(DownloadTaskRecord(url: "https://a.com/2", fileName: "2.zip", status: .downloading))
        let id2 = try coordinator.registerPreparing(platform: .quark, accountId: quarkAccount.id, accountFingerprint: quarkFp, operationId: "op2", displayName: "2.zip", ownership: .yunxTemp, cleanupTiming: .afterDownload)
        try coordinator.attachRemoteObject(id: id2, remoteObjectId: "fid_deleted", taskId: t2, usageState: .activeDownload)
        try db.deleteTask(id: t2)

        // 3. 暂停任务必须保留远端临时项
        let t3 = try db.insertTask(DownloadTaskRecord(url: "https://a.com/3", fileName: "3.zip", status: .paused))
        let id3 = try coordinator.registerPreparing(platform: .quark, accountId: quarkAccount.id, accountFingerprint: quarkFp, operationId: "op3", displayName: "3.zip", ownership: .yunxTemp, cleanupTiming: .afterDownload)
        try coordinator.attachRemoteObject(id: id3, remoteObjectId: "fid_paused", taskId: t3, usageState: .pausedOrRetryable)

        // 4. 用户主动转存永久保留
        let id4 = try coordinator.registerPreparing(platform: .quark, accountId: quarkAccount.id, accountFingerprint: quarkFp, operationId: "op4", displayName: "4.zip", ownership: .userSaved, cleanupTiming: .afterDownload)
        try coordinator.attachRemoteObject(id: id4, remoteObjectId: "fid_user_saved", usageState: .completed)

        // 5. 账号已切换/不匹配 -> needsReview
        let id5 = try coordinator.registerPreparing(platform: .quark, accountId: quarkAccount.id, accountFingerprint: "old_stale_fingerprint", operationId: "op5", displayName: "5.zip", ownership: .yunxTemp, cleanupTiming: .afterDownload)
        try coordinator.attachRemoteObject(id: id5, remoteObjectId: "fid_wrong_acct", usageState: .deletedByUser)

        // 6. 远端已不存在 (alreadyGone) -> cleaned
        let id6 = try coordinator.registerPreparing(platform: .quark, accountId: quarkAccount.id, accountFingerprint: quarkFp, operationId: "op6", displayName: "6.zip", ownership: .yunxTemp, cleanupTiming: .afterDownload)
        try coordinator.attachRemoteObject(id: id6, remoteObjectId: "fid_gone", usageState: .deletedByUser)

        // 7. 清理结果失败可重试且不影响下载完成态
        let baiduAcct = try accountStore.saveCloudAccount(
            platform: .baidu,
            credentials: CloudAccountCredentials(cookie: "BDUSS=ok; STOKEN=ok"),
            nickname: "百度测试"
        )
        let baiduFp = try accountStore.accountFingerprint(platform: .baidu, id: baiduAcct.id)!
        let id7 = try coordinator.registerPreparing(platform: .baidu, accountId: baiduAcct.id, accountFingerprint: baiduFp, operationId: "op7", displayName: "7.zip", ownership: .yunxTemp, cleanupTiming: .immediateAfterLink)
        try coordinator.attachRemoteObject(id: id7, remoteObjectId: "path_7", usageState: .completed)
        try coordinator.markImmediateCleanupOutcome(id: id7, outcome: .retryableFailure("timeout"))

        final class MockCleaner: RemoteTempCleaner, @unchecked Sendable {
            let cleanedFids = LockedBox<[String]>([])
            func cleanup(item: RemoteTempItem) async -> RemoteCleanupOutcome {
                cleanedFids.withLock { $0.append(item.remoteObjectId) }
                if item.remoteObjectId == "fid_gone" { return .alreadyGone }
                if item.remoteObjectId == "path_7" { return .retryableFailure("still timeout") }
                return .deleted
            }
        }
        let cleaner = MockCleaner()
        try await coordinator.reconcileOnStartup(cleaner: cleaner)

        XCTAssertEqual(try db.fetchTempItem(id: id1)?.cleanupState, .cleaned)
        XCTAssertEqual(try db.fetchTempItem(id: id2)?.cleanupState, .cleaned)
        XCTAssertEqual(try db.fetchTempItem(id: id3)?.cleanupState, .pending)
        XCTAssertEqual(try db.fetchTempItem(id: id4)?.cleanupState, .kept)
        XCTAssertEqual(try db.fetchTempItem(id: id5)?.cleanupState, .needsReview)
        XCTAssertEqual(try db.fetchTempItem(id: id6)?.cleanupState, .cleaned)
        XCTAssertEqual(try db.fetchTempItem(id: id7)?.cleanupState, .failedRetryable)
        XCTAssertFalse(cleaner.cleanedFids.get().contains("fid_paused"))
        XCTAssertFalse(cleaner.cleanedFids.get().contains("fid_user_saved"))
    }
}
