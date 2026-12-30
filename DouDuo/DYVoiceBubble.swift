import SwiftUI
import AVFoundation
import CryptoKit

/// 语音条播放：全局共享一个 AVPlayer（点另一条自动停上一条）。
/// 音频文件先下载到本地再播（避免 AVPlayer 流式请求 CDN 鉴权问题）；带 skey 的语音是 AES-GCM 加密的，
/// 解密方式与私信照片一致（combined 格式，skey 为十六进制密钥，见 DYEncryptedImageCache.decrypt）。
@MainActor
final class DYVoicePlayback: ObservableObject {
    static let shared = DYVoicePlayback()
    @Published private(set) var currentKey: String?
    @Published private(set) var playing = false
    private var player: AVPlayer?
    private var endToken: NSObjectProtocol?

    private struct PlaybackError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// 点同一条：暂停/继续；点另一条：停掉上一条再加载新的。
    func toggle(key: String, url: URL?, skey: String) async {
        if currentKey == key {
            if playing {
                player?.pause()
                playing = false
            } else {
                player?.play()
                playing = true
            }
            return
        }
        stop()
        guard let url else {
            DYActionHUD.show("这条语音没有可播放的地址", icon: "exclamationmark.circle.fill", duration: 2.5)
            return
        }
        currentKey = key
        do {
            let file = try await localFile(url: url, skey: skey)
            guard currentKey == key, !Task.isCancelled else { return }
            let item = AVPlayerItem(url: file)
            let p = AVPlayer(playerItem: item)
            player = p
            endToken = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.currentKey == key else { return }
                    self.stop()
                }
            }
            p.play()
            playing = true
            DYLiveModel.log("DDVOICE play ok bytes=\(((try? Data(contentsOf: file))?.count) ?? -1)")
        } catch {
            guard currentKey == key else { return }
            stop()
            DYActionHUD.show("语音播放失败", icon: "exclamationmark.circle.fill", duration: 2.5)
            DYLiveModel.log("DDVOICE play fail \(error.localizedDescription)")
        }
    }

    func stop() {
        if let endToken {
            NotificationCenter.default.removeObserver(endToken)
            self.endToken = nil
        }
        player?.pause()
        player = nil
        playing = false
        currentKey = nil
    }

    func stopIfCurrent(key: String) {
        if currentKey == key { stop() }
    }

    private static func ext(for data: Data) -> String {
        guard data.count >= 12 else { return "m4a" }
        let b0 = [UInt8](data.prefix(12))
        if b0[4] == 0x66, b0[5] == 0x74, b0[6] == 0x79, b0[7] == 0x70 { return "m4a" } // ftyp (mp4)
        if b0[0] == 0x49, b0[1] == 0x44, b0[2] == 0x33 { return "mp3" } // ID3
        if b0[0] == 0xFF, (b0[1] & 0xE0) == 0xE0, (b0[1] & 0x06) == 0x00 { return "aac" } // ADTS
        if b0[0] == 0xFF, (b0[1] & 0xE0) == 0xE0 { return "mp3" } // MPEG frame sync
        if b0[0] == 0x4F, b0[1] == 0x67, b0[2] == 0x67, b0[3] == 0x53 { return "ogg" } // OggS
        return "m4a"
    }

    private func localFile(url: URL, skey: String) async throws -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("native-chat-voice", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = SHA256.hash(data: Data((url.absoluteString + "|" + skey).utf8))
            .map { String(format: "%02x", $0) }.joined()
        // 已缓存任意扩展名则直接复用
        let existing = (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.first(where: { $0.hasPrefix(name + ".") })
        if let existing { return dir.appendingPathComponent(existing) }
        let (data, resp) = try await URLSession.shared.data(from: url)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 200
        guard status == 200, !data.isEmpty else {
            throw PlaybackError(message: "下载失败 HTTP \(status)")
        }
        var plain = data
        if !skey.isEmpty {
            if let decrypted = DYEncryptedImageCache.decrypt(data, hexKey: skey) {
                plain = decrypted
            } else {
                DYLiveModel.log("DDVOICE decrypt fail bytes=\(data.count) keylen=\(skey.count)")
            }
        }
        let file = dir.appendingPathComponent(name + "." + Self.ext(for: plain))
        try plain.write(to: file, options: .atomic)
        return file
    }
}

struct DYVoiceBubbleView: View {
    let url: URL?
    let durationMS: Int
    let skey: String
    @ObservedObject private var playback = DYVoicePlayback.shared

    private var key: String { "\(url?.absoluteString ?? "")|\(skey)|\(durationMS)" }
    private var active: Bool { playback.currentKey == key }
    private var playing: Bool { active && playback.playing }
    private var seconds: Int {
        let s = durationMS >= 1000 ? durationMS / 1000 : durationMS
        return max(1, s)
    }
    private var width: CGFloat { min(200, max(60, 64 + CGFloat(seconds) * 4)) }
    private let barHeights: [CGFloat] = [6, 10, 14, 8, 12, 16, 9, 13, 7, 11, 15, 8]

    var body: some View {
        Button {
            Task { await playback.toggle(key: key, url: url, skey: skey) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: playing ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 20))
                HStack(alignment: .center, spacing: 2) {
                    ForEach(Array(barHeights.enumerated()), id: \.offset) { _, h in
                        Capsule().frame(width: 2, height: h)
                    }
                }
                .frame(height: 18)
                Text("\(seconds)″").font(.caption.monospacedDigit())
                if url == nil {
                    Image(systemName: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                }
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 12).padding(.vertical, 9)
            .frame(width: width, alignment: .leading)
            .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("语音 \(seconds) 秒")
        .accessibilityHint(url == nil ? "这条语音无法播放" : (playing ? "暂停语音" : "播放语音"))
    }
}
