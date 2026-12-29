// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (DashMuxer.kt & AudioExtractor.kt)

import AVFoundation
import CoreMedia
import Foundation
import YunXCore

/// B 站 DASH 音视频无损合轨与封装转换（基于 AVAssetReader + AVAssetWriter passthrough，不重编码）
public enum DashMuxer {
    /// 预览通过同一回环会话读取两条流，不必先下载完整文件。
    public static func previewComposition(videoURL: URL) async throws -> AVComposition {
        let audioURL = videoURL.deletingLastPathComponent().appendingPathComponent("audio.m4a")
        let composition = AVMutableComposition()
        for (url, kind) in [(videoURL, AVMediaType.video), (audioURL, AVMediaType.audio)] {
            let asset = AVURLAsset(url: url)
            guard let source = try await asset.loadTracks(withMediaType: kind).first,
                  let track = composition.addMutableTrack(withMediaType: kind, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw YunXError.unsupported("未能加载 DASH 音视频轨道")
            }
            let range = try await source.load(.timeRange)
            try Task.checkCancellation()
            try track.insertTimeRange(range, of: source, at: .zero)
            if kind == .video { track.preferredTransform = try await source.load(.preferredTransform) }
        }
        return composition
    }

    public static func mux(
        videoURL: URL,
        audioURL: URL,
        outputURL: URL,
        onProgress: @escaping @Sendable (Int) -> Void = { _ in }
    ) async throws -> Bool {
        let videoAsset = AVURLAsset(url: videoURL)
        let audioAsset = AVURLAsset(url: audioURL)

        let videoTracks = try await videoAsset.loadTracks(withMediaType: .video)
        let audioTracks = try await audioAsset.loadTracks(withMediaType: .audio)
        guard let srcVideo = videoTracks.first, let srcAudio = audioTracks.first else {
            return false
        }

        let videoFmtDescs = try await srcVideo.load(.formatDescriptions)
        let audioFmtDescs = try await srcAudio.load(.formatDescriptions)
        let preferredTransform = try await srcVideo.load(.preferredTransform)
        let videoDuration = try await videoAsset.load(.duration)
        let rawDur = CMTimeGetSeconds(videoDuration)
        let durationSec = (rawDur.isFinite && rawDur > 0.01) ? rawDur : 0.01

        try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        let videoReader = try AVAssetReader(asset: videoAsset)
        let audioReader = try AVAssetReader(asset: audioAsset)

        let videoOut = AVAssetReaderTrackOutput(track: srcVideo, outputSettings: nil)
        let audioOut = AVAssetReaderTrackOutput(track: srcAudio, outputSettings: nil)
        videoOut.alwaysCopiesSampleData = false
        audioOut.alwaysCopiesSampleData = false

        guard videoReader.canAdd(videoOut), audioReader.canAdd(audioOut) else { return false }
        videoReader.add(videoOut)
        audioReader.add(audioOut)

        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoFmtDescs.first)
        let audioIn = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: audioFmtDescs.first)
        videoIn.expectsMediaDataInRealTime = false
        audioIn.expectsMediaDataInRealTime = false
        videoIn.transform = preferredTransform

        guard writer.canAdd(videoIn), writer.canAdd(audioIn) else { return false }
        writer.add(videoIn)
        writer.add(audioIn)

        guard videoReader.startReading(), audioReader.startReading(), writer.startWriting() else {
            return false
        }
        writer.startSession(atSourceTime: .zero)

        let vQueue = DispatchQueue(label: "com.yunx.mux.video")
        let aQueue = DispatchQueue(label: "com.yunx.mux.audio")
        let lastPercent = LockedBox(-1)

        let wBox = UncheckedSendable(writer)
        let vrBox = UncheckedSendable(videoReader)
        let voBox = UncheckedSendable(videoOut)
        let viBox = UncheckedSendable(videoIn)
        let arBox = UncheckedSendable(audioReader)
        let aoBox = UncheckedSendable(audioOut)
        let aiBox = UncheckedSendable(audioIn)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let group = DispatchGroup()
            group.enter()
            viBox.value.requestMediaDataWhenReady(on: vQueue) {
                while viBox.value.isReadyForMoreMediaData {
                    if vrBox.value.status == .reading, let sample = voBox.value.copyNextSampleBuffer() {
                        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                        let rawPts = CMTimeGetSeconds(pts)
                        let ratio = (rawPts.isFinite && rawPts >= 0) ? (rawPts / durationSec) : 0
                        let pct = ratio.isFinite ? min(99, max(0, Int(ratio * 100.0))) : 0
                        let changed = lastPercent.withLock { last -> Bool in
                            if pct != last {
                                last = pct
                                return true
                            }
                            return false
                        }
                        if changed { onProgress(pct) }
                        if !viBox.value.append(sample) {
                            vrBox.value.cancelReading()
                            viBox.value.markAsFinished()
                            group.leave()
                            return
                        }
                    } else {
                        viBox.value.markAsFinished()
                        group.leave()
                        return
                    }
                }
            }

            group.enter()
            aiBox.value.requestMediaDataWhenReady(on: aQueue) {
                while aiBox.value.isReadyForMoreMediaData {
                    if arBox.value.status == .reading, let sample = aoBox.value.copyNextSampleBuffer() {
                        if !aiBox.value.append(sample) {
                            arBox.value.cancelReading()
                            aiBox.value.markAsFinished()
                            group.leave()
                            return
                        }
                    } else {
                        aiBox.value.markAsFinished()
                        group.leave()
                        return
                    }
                }
            }

            group.notify(queue: DispatchQueue.global(qos: .utility)) {
                wBox.value.finishWriting {
                    if wBox.value.status == .completed {
                        onProgress(100)
                        cont.resume()
                    } else {
                        cont.resume(throwing: wBox.value.error ?? YunXError.server(code: "MUX", message: "音视频合轨失败"))
                    }
                }
            }
        }

        let size = (try? FileManager.default.attributesOfItem(atPath: outputURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        if size <= 0 {
            try? FileManager.default.removeItem(at: outputURL)
            return false
        }
        return true
    }

    public static func remuxToMp4(inputURL: URL, outputURL: URL) async throws -> Bool {
        let asset = AVURLAsset(url: inputURL)
        let tracks = try await asset.load(.tracks)
        guard !tracks.isEmpty else { return false }

        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        let reader = try AVAssetReader(asset: asset)

        var pairs = [(UncheckedSendable<AVAssetReaderTrackOutput>, UncheckedSendable<AVAssetWriterInput>, DispatchQueue)]()
        for (idx, track) in tracks.enumerated() {
            let mediaType = track.mediaType
            guard mediaType == .video || mediaType == .audio else { continue }
            let descs = try await track.load(.formatDescriptions)
            let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            out.alwaysCopiesSampleData = false
            let inp = AVAssetWriterInput(mediaType: mediaType, outputSettings: nil, sourceFormatHint: descs.first)
            inp.expectsMediaDataInRealTime = false
            if mediaType == .video {
                inp.transform = try await track.load(.preferredTransform)
            }
            if reader.canAdd(out) && writer.canAdd(inp) {
                reader.add(out)
                writer.add(inp)
                pairs.append((UncheckedSendable(out), UncheckedSendable(inp), DispatchQueue(label: "com.yunx.remux.\(idx)")))
            }
        }
        guard !pairs.isEmpty, reader.startReading(), writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)

        let wBox = UncheckedSendable(writer)
        let rBox = UncheckedSendable(reader)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let group = DispatchGroup()
            for (outBox, inpBox, q) in pairs {
                group.enter()
                inpBox.value.requestMediaDataWhenReady(on: q) {
                    while inpBox.value.isReadyForMoreMediaData {
                        if rBox.value.status == .reading, let s = outBox.value.copyNextSampleBuffer() {
                            if !inpBox.value.append(s) {
                                rBox.value.cancelReading()
                                inpBox.value.markAsFinished()
                                group.leave()
                                return
                            }
                        } else {
                            inpBox.value.markAsFinished()
                            group.leave()
                            return
                        }
                    }
                }
            }
            group.notify(queue: DispatchQueue.global(qos: .utility)) {
                wBox.value.finishWriting {
                    if wBox.value.status == .completed {
                        cont.resume()
                    } else {
                        cont.resume(throwing: wBox.value.error ?? YunXError.server(code: "REMUX", message: "视频换封装失败"))
                    }
                }
            }
        }
        return ((try? FileManager.default.attributesOfItem(atPath: outputURL.path)[.size] as? NSNumber)?.int64Value ?? 0) > 0
    }
}

/// 纯 Swift MPEG-TS 音频抽取（供 AcFun 等本地 .ts HLS 流抽取 ADTS AAC 再无损转封装为 .m4a）
public enum MPEGTSAudioDemuxer {
    public static func isMPEGTS(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url),
              let data = try? handle.read(upToCount: 376) else {
            return false
        }
        try? handle.close()
        let bytes = [UInt8](data)
        return bytes.count >= 189 && bytes[0] == 0x47 && bytes[188] == 0x47
    }

    public static func extractAAC(from tsURL: URL, to aacURL: URL) throws -> Bool {
        let data = try Data(contentsOf: tsURL)
        let bytes = [UInt8](data)
        guard bytes.count >= 188 else { return false }

        var pmtPid: UInt16?
        var audioPid: UInt16?
        var currentPes = [UInt8]()
        var adtsOut = Data()

        func flushPes() {
            guard !currentPes.isEmpty else { return }
            if currentPes.count >= 9,
               currentPes[0] == 0x00, currentPes[1] == 0x00, currentPes[2] == 0x01 {
                let headerDataLen = Int(currentPes[8])
                let payloadStart = 9 + headerDataLen
                if payloadStart < currentPes.count {
                    adtsOut.append(contentsOf: currentPes[payloadStart...])
                }
            }
            currentPes.removeAll(keepingCapacity: true)
        }

        var offset = 0
        while offset + 188 <= bytes.count {
            if bytes[offset] != 0x47 {
                offset += 1
                continue
            }
            let pusi = (bytes[offset + 1] & 0x40) != 0
            let pid = (UInt16(bytes[offset + 1] & 0x1F) << 8) | UInt16(bytes[offset + 2])
            let afc = (bytes[offset + 3] & 0x30) >> 4
            var pos = offset + 4
            if afc == 2 || afc == 0 {
                offset += 188
                continue
            }
            if afc == 3 {
                guard pos < offset + 188 else { offset += 188; continue }
                let afLen = Int(bytes[pos])
                pos += 1 + afLen
            }
            guard pos < offset + 188 else { offset += 188; continue }
            let payloadEnd = offset + 188

            if pid == 0x0000 && pusi {
                let ptrField = Int(bytes[pos])
                pos += 1 + ptrField
                if pos + 12 <= payloadEnd, bytes[pos] == 0x00 {
                    let secLen = (Int(bytes[pos + 1] & 0x0F) << 8) | Int(bytes[pos + 2])
                    var p = pos + 8
                    let end = min(payloadEnd, pos + 3 + secLen - 4)
                    while p + 4 <= end {
                        let progNum = (UInt16(bytes[p]) << 8) | UInt16(bytes[p + 1])
                        let mapPid = (UInt16(bytes[p + 2] & 0x1F) << 8) | UInt16(bytes[p + 3])
                        if progNum != 0 {
                            pmtPid = mapPid
                            break
                        }
                        p += 4
                    }
                }
            } else if let pmt = pmtPid, pid == pmt, pusi {
                let ptrField = Int(bytes[pos])
                pos += 1 + ptrField
                if pos + 12 <= payloadEnd, bytes[pos] == 0x02 {
                    let secLen = (Int(bytes[pos + 1] & 0x0F) << 8) | Int(bytes[pos + 2])
                    let progInfoLen = (Int(bytes[pos + 10] & 0x0F) << 8) | Int(bytes[pos + 11])
                    var p = pos + 12 + progInfoLen
                    let end = min(payloadEnd, pos + 3 + secLen - 4)
                    while p + 5 <= end {
                        let streamType = bytes[p]
                        let elemPid = (UInt16(bytes[p + 1] & 0x1F) << 8) | UInt16(bytes[p + 2])
                        let esInfoLen = (Int(bytes[p + 3] & 0x0F) << 8) | Int(bytes[p + 4])
                        if streamType == 0x0F || streamType == 0x11 {
                            audioPid = elemPid
                            break
                        }
                        p += 5 + esInfoLen
                    }
                }
            } else if let apid = audioPid, pid == apid {
                if pusi {
                    flushPes()
                }
                currentPes.append(contentsOf: bytes[pos..<payloadEnd])
            }
            offset += 188
        }
        flushPes()
        guard !adtsOut.isEmpty else { return false }
        try adtsOut.write(to: aacURL)
        return true
    }
}

/// 音轨无损抽取为 `.m4a`
public enum AudioExtractor {
    public static func extract(
        inputURL: URL,
        outputURL: URL,
        onProgress: @escaping @Sendable (Int) -> Void = { _ in }
    ) async throws -> Bool {
        var sourceURL = inputURL
        var tempAAC: URL?
        defer {
            if let tempAAC {
                try? FileManager.default.removeItem(at: tempAAC)
            }
        }

        if MPEGTSAudioDemuxer.isMPEGTS(inputURL) {
            let aac = outputURL.deletingLastPathComponent().appendingPathComponent("ts_extract_\(UUID().uuidString).aac")
            guard try MPEGTSAudioDemuxer.extractAAC(from: inputURL, to: aac) else {
                return false
            }
            tempAAC = aac
            sourceURL = aac
        }

        let asset = AVURLAsset(url: sourceURL)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard let srcAudio = audioTracks.first else {
            return false
        }
        let descs = try await srcAudio.load(.formatDescriptions)
        let duration = try await asset.load(.duration)
        let rawDur = CMTimeGetSeconds(duration)
        let durationSec = (rawDur.isFinite && rawDur > 0.01) ? rawDur : 0.01

        try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .m4a)
        let reader = try AVAssetReader(asset: asset)

        let out = AVAssetReaderTrackOutput(track: srcAudio, outputSettings: nil)
        out.alwaysCopiesSampleData = false
        let inp = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: descs.first)
        inp.expectsMediaDataInRealTime = false

        guard reader.canAdd(out), writer.canAdd(inp) else { return false }
        reader.add(out)
        writer.add(inp)
        guard reader.startReading(), writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)

        let q = DispatchQueue(label: "com.yunx.audio.extract")
        let wBox = UncheckedSendable(writer)
        let rBox = UncheckedSendable(reader)
        let oBox = UncheckedSendable(out)
        let iBox = UncheckedSendable(inp)
        let lastPercent = LockedBox(-1)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            iBox.value.requestMediaDataWhenReady(on: q) {
                while iBox.value.isReadyForMoreMediaData {
                    if rBox.value.status == .reading, let sample = oBox.value.copyNextSampleBuffer() {
                        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                        let rawPts = CMTimeGetSeconds(pts)
                        let ratio = (rawPts.isFinite && rawPts >= 0) ? (rawPts / durationSec) : 0
                        let pct = ratio.isFinite ? min(99, max(0, Int(ratio * 100.0))) : 0
                        let changed = lastPercent.withLock { last -> Bool in
                            if pct != last {
                                last = pct
                                return true
                            }
                            return false
                        }
                        if changed { onProgress(pct) }
                        if !iBox.value.append(sample) {
                            rBox.value.cancelReading()
                            iBox.value.markAsFinished()
                            wBox.value.finishWriting {
                                cont.resume(throwing: wBox.value.error ?? YunXError.server(code: "AUDIO", message: "音频写入失败"))
                            }
                            return
                        }
                    } else {
                        iBox.value.markAsFinished()
                        wBox.value.finishWriting {
                            if wBox.value.status == .completed {
                                onProgress(100)
                                cont.resume()
                            } else {
                                cont.resume(throwing: wBox.value.error ?? YunXError.server(code: "AUDIO", message: "音频抽取失败"))
                            }
                        }
                        return
                    }
                }
            }
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: outputURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        if size <= 0 {
            try? FileManager.default.removeItem(at: outputURL)
            return false
        }
        return true
    }
}
