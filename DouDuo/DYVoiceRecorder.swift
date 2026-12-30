import SwiftUI
import AVFoundation

/// 实验性语音录制（AAC .m4a，单声道 44.1kHz，最长 60 秒，最短 0.5 秒）。
/// 录音前把音频会话切到 .playAndRecord，结束/取消后恢复原来的 category 并停用录音会话，
/// 避免录完音后视频没声。全程由用户显式点「开始录音」「停止并发送」或「取消」。
@MainActor
final class DYVoiceRecorder: NSObject, ObservableObject {
    struct Result {
        let data: Data
        let durationMS: Int
    }

    static let maxDuration: TimeInterval = 60
    static let minDuration: TimeInterval = 0.5

    @Published private(set) var recording = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var limitReached = false
    @Published var error: String?

    private var recorder: AVAudioRecorder?
    private var fileURL: URL?
    private var startedAt: Date?
    private var ticker: Task<Void, Never>?
    private var savedSession: (category: AVAudioSession.Category, options: AVAudioSession.CategoryOptions, mode: AVAudioSession.Mode)?

    func requestPermission() async -> Bool {
        if #available(iOS 17.0, *) {
            return await AVAudioApplication.requestRecordPermission()
        } else {
            return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                AVAudioSession.sharedInstance().requestRecordPermission { ok in cont.resume(returning: ok) }
            }
        }
    }

    /// 开始录音。失败返回 false，原因写在 error。
    func start() async -> Bool {
        guard !recording else { return true }
        error = nil
        limitReached = false
        if let old = fileURL { try? FileManager.default.removeItem(at: old); fileURL = nil }
        guard await requestPermission() else {
            error = "没有麦克风权限，请到系统设置里允许后再试"
            return false
        }
        let session = AVAudioSession.sharedInstance()
        savedSession = (session.category, session.categoryOptions, session.mode)
        do {
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
            try session.setActive(true)
        } catch {
            restoreSession()
            self.error = "录音启动失败：\(error.localizedDescription)"
            return false
        }
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("voice-rec", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("rec-\(UUID().uuidString).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44100.0,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
        ]
        do {
            let rec = try AVAudioRecorder(url: url, settings: settings)
            guard rec.record() else {
                restoreSession()
                self.error = "录音启动失败，请稍后重试"
                return false
            }
            recorder = rec
            fileURL = url
            startedAt = Date()
            elapsed = 0
            recording = true
        } catch {
            restoreSession()
            self.error = "录音启动失败：\(error.localizedDescription)"
            return false
        }
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, self.recording, let started = self.startedAt else { return }
                let t = Date().timeIntervalSince(started)
                self.elapsed = t
                if t >= Self.maxDuration {
                    // 到 60 秒自动停录（保存文件，等界面触发发送）
                    self.stopCapture(limit: true)
                    return
                }
            }
        }
        return true
    }

    /// 停止录音并返回数据（毫秒）。太短（<0.5s）或读取失败返回 nil 并清理文件。
    /// 也用于 60 秒自动停录之后（此时 recording 已为 false，文件还在）。
    func stop() -> Result? {
        if recording { stopCapture(limit: false) }
        guard fileURL != nil, elapsed > 0 else { return nil }
        let url = fileURL
        fileURL = nil
        let duration = elapsed
        defer { if let url { try? FileManager.default.removeItem(at: url) } }
        guard duration >= Self.minDuration, let url, let data = try? Data(contentsOf: url), !data.isEmpty else {
            error = "录音太短，已取消"
            elapsed = 0
            limitReached = false
            return nil
        }
        elapsed = 0
        limitReached = false
        return Result(data: data, durationMS: Int(duration * 1000))
    }

    func cancelRecording() {
        guard recording || fileURL != nil else { return }
        if recording { stopCapture(limit: false) }
        ticker?.cancel(); ticker = nil
        if let url = fileURL { try? FileManager.default.removeItem(at: url) }
        fileURL = nil
        elapsed = 0
        limitReached = false
        error = nil
    }

    private func stopCapture(limit: Bool) {
        guard recording else { return }
        recording = false
        ticker?.cancel(); ticker = nil
        if let started = startedAt { elapsed = Date().timeIntervalSince(started) }
        recorder?.stop()
        recorder = nil
        restoreSession()
        if limit {
            limitReached = true
        }
    }

    private func restoreSession() {
        let session = AVAudioSession.sharedInstance()
        DDAudioSessionGuard.allowDeactivate {
            if let saved = savedSession {
                try? session.setCategory(saved.category, mode: saved.mode, options: saved.options)
            }
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
        }
        savedSession = nil
    }
}

/// 录音条：红色计时 + 「停止并发送」+「取消」，旁边标「实验」并提示可能触发抖音风控。
struct DYVoiceRecordBar: View {
    @ObservedObject var recorder: DYVoiceRecorder
    let sending: Bool
    let onSend: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                if recorder.recording {
                    Circle().fill(.red).frame(width: 10, height: 10)
                    Text(String(format: "%.1f″", recorder.elapsed))
                        .font(.subheadline.monospacedDigit())
                    Text("实验").font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.orange.opacity(0.2))).foregroundStyle(.orange)
                    Spacer()
                    Button("取消") { recorder.cancelRecording() }
                        .buttonStyle(.bordered)
                    Button(sending ? "发送中…" : "停止并发送") { onSend() }
                        .buttonStyle(.borderedProminent)
                        .disabled(sending)
                } else if recorder.limitReached {
                    Text("已录满 60 秒").font(.caption)
                    Spacer()
                    Button("重录") { recorder.cancelRecording() }
                        .buttonStyle(.bordered)
                        .disabled(sending)
                    Button(sending ? "发送中…" : "发送录音") { onSend() }
                        .buttonStyle(.borderedProminent)
                        .disabled(sending)
                } else {
                    Button("开始录音") { Task { _ = await recorder.start() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(sending)
                    Text("实验 · 可能触发抖音风控").font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    Button("取消") { recorder.cancelRecording(); onClose() }
                        .buttonStyle(.bordered)
                }
            }
            if let e = recorder.error {
                Text(e).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))

    }
}
