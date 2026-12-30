import SwiftUI
import PhotosUI

struct DYChatComposer: View {
    @ObservedObject var model: DYChatComposerModel
    var active: Bool
    var bridge: DouyinBridge? = nil
    @State private var focused = false
    @State private var emojiOpen = false
    @State private var pickedPhoto: PhotosPickerItem?
    @State private var photoDraft: DYCommentImageDraft?
    @State private var photoLoading = false
    @State private var photoError: String?
    @StateObject private var voiceRecorder = DYVoiceRecorder()
    @State private var voiceOpen = false

    var body: some View {
        VStack(spacing: 8) {
            if let error = model.error {
                HStack(spacing: 12) {
                    Text(error)
                    Button("复制输入并恢复") { Task { await model.copyAndRecover() } }
                }
                    .font(.footnote)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .glassEffect(.regular, in: .capsule)
                    .accessibilityIdentifier("douyin.messages.composer.error")
            }
            if emojiOpen {
                DYChatEmojiPanel(onInsert: model.insert, onDelete: model.deleteBackward)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if voiceOpen {
                DYVoiceRecordBar(recorder: voiceRecorder, sending: model.voiceSending,
                                 onSend: { sendVoiceRecording() },
                                 onClose: { voiceOpen = false })
            }
            HStack(spacing: 0) {
                if focused {
                    // 系统键盘和多数第三方键盘没有「收起」键：输入时给一个写明「收起」的按钮
                    Button { focused = false } label: {
                        HStack(spacing: 2) {
                            Image(systemName: "chevron.down").font(.caption2.weight(.bold))
                            Text("收起").font(.caption)
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 9).frame(height: 32)
                        .background(Capsule().fill(Color.white.opacity(0.12)))
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .padding(.leading, 8)
                    .accessibilityLabel("收起键盘")
                    .accessibilityIdentifier("douyin.messages.composer.hideKeyboard")
                    .transition(.opacity)
                }
                DYChatTextEditor(text: model.text, active: active, editable: !model.working, focused: $focused, onEdit: model.edit)
                    .padding(.vertical, 8)
                    .overlay(alignment: .topLeading) {
                        if model.text.isEmpty {
                            Text("发送消息").font(.body).foregroundStyle(.secondary)
                                .padding(.top, 8).allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .padding(.leading, focused ? 2 : 20).padding(.trailing, 6)
                voiceButton
                photoButton
                emojiButton
                action(.send, label: "发送", image: "MessageSend", size: 32)
                    .opacity(model.canSend ? 1 : 0.35)
                    .disabled(!model.canSend)
            }
            .padding(.trailing, 8)
            .frame(minHeight: 44)
            .glassEffect(.regular, in: .capsule)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { model.height = $0 }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("douyin.messages.composer")
        }
        .animation(.easeOut(duration: 0.15), value: focused)
        .animation(.easeOut(duration: 0.2), value: emojiOpen)
        .onChange(of: active) { _, active in
            if !active {
                focused = false; emojiOpen = false
                voiceOpen = false
                voiceRecorder.cancelRecording()
            }
        }
        .onChange(of: focused) { _, focused in
            model.isEditing = focused
            if focused { emojiOpen = false }
        }
        .task(id: emojiOpen) {
            if emojiOpen, let bridge { await DYEmojiStore.shared.load(bridge: bridge) }
        }
        .onChange(of: pickedPhoto) { _, item in
            guard let item else { return }
            Task { await loadPhoto(item) }
        }
        .sheet(item: Binding(get: { photoDraft.map(DYChatPhotoConfirm.Item.init) }, set: { if $0 == nil { photoDraft = nil } })) { item in
            DYChatPhotoConfirm(image: item.draft.preview, sending: model.working,
                onCancel: { photoDraft = nil },
                onSend: {
                    let draft = item.draft
                    Task {
                        _ = await model.sendImage(draft)
                        photoDraft = nil
                    }
                })
                .presentationDetents([.height(380)])
                .presentationDragIndicator(.visible)
                .interactiveDismissDisabled(model.working)
        }
        .alert("图片不能发送", isPresented: Binding(get: { photoError != nil }, set: { if !$0 { photoError = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(photoError ?? "") }
        .onDisappear { model.isEditing = false; voiceRecorder.cancelRecording() }
    }

    private var voiceButton: some View {
        Button {
            focused = false
            emojiOpen = false
            voiceRecorder.error = nil
            if voiceOpen { voiceRecorder.cancelRecording() }
            voiceOpen.toggle()
        } label: {
            Image(systemName: voiceOpen ? "keyboard" : "mic.fill")
                .font(.system(size: 19, weight: .regular))
                .overlay(alignment: .topTrailing) {
                    if !voiceOpen {
                        Text("实验")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.orange)
                            .offset(x: 10, y: -6)
                    }
                }
                .frame(width: 40, height: 44).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(voiceOpen ? "收起语音录制" : "语音（实验，可能触发抖音风控）")
        .accessibilityIdentifier("douyin.messages.composer.voice")
        .disabled(model.working || !active || model.voiceSending)
    }

    private func sendVoiceRecording() {
        guard !model.voiceSending else { return }
        guard let result = voiceRecorder.stop() else { return }
        Task {
            let outcome = await model.sendVoiceExperimental(data: result.data, durationMS: result.durationMS)
            switch outcome {
            case .voiceSent:
                DYActionHUD.show("语音条已发送", icon: "paperplane.fill", duration: 2.5)
                voiceOpen = false
            case .notSent(let why):
                DYActionHUD.show("未发送：\(why)", icon: "exclamationmark.circle.fill", duration: 3)
            case .rejected(let why):
                DYActionHUD.show("抖音拒绝了这次语音发送：\(why)", icon: "exclamationmark.circle.fill", duration: 3)
            case .unconfirmed:
                DYActionHUD.show("语音发送结果未确认，请检查聊天记录", icon: "exclamationmark.circle.fill", duration: 3)
            case .riskStopped:
                DYActionHUD.show("抖音风控拦截了这次语音直发，登录可能受影响，请检查登录状态；建议近期只发文字",
                                 icon: "exclamationmark.triangle.fill", duration: 5)
                voiceOpen = false
            }
        }
    }

    private var photoButton: some View {
        PhotosPicker(selection: $pickedPhoto, matching: .images, photoLibrary: .shared()) {
            Group {
                if photoLoading { ProgressView() }
                else { Image("MessageAttachment").resizable().scaledToFit().frame(width: 28, height: 28) }
            }
            .frame(width: 40, height: 44).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("发送图片")
        .accessibilityIdentifier("douyin.messages.composer.attachment")
        .disabled(model.working || !active || photoLoading)
        .simultaneousGesture(TapGesture().onEnded { focused = false; emojiOpen = false })
    }

    private func loadPhoto(_ item: PhotosPickerItem) async {
        photoLoading = true
        defer { photoLoading = false; pickedPhoto = nil }
        guard let raw = try? await item.loadTransferable(type: Data.self) else {
            photoError = "没能读取这张图片"
            return
        }
        let prepared = await Task.detached(priority: .userInitiated) { DYCommentImagePrep.prepare(raw) }.value
        if let prepared { photoDraft = prepared } else { photoError = "这张图片用不了（格式不支持或太大）" }
    }

    private var emojiButton: some View {
        Button {
            focused = false
            emojiOpen.toggle()
        } label: {
            Group {
                if emojiOpen {
                    Image(systemName: "keyboard").font(.system(size: 20, weight: .regular)).foregroundStyle(.primary)
                } else {
                    Image("MessageEmoji").resizable().scaledToFit().frame(width: 28, height: 28)
                }
            }
            .frame(width: 40, height: 44).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(emojiOpen ? "收起表情" : "表情")
        .accessibilityIdentifier("douyin.messages.composer.emoji")
        .disabled(model.working || !active)
    }

    private func action(_ action: DYChatComposerBridge.Action, label: String, image: String, size: CGFloat) -> some View {
        Button {
            if action != .send { focused = false }
            Task { await model.perform(action) }
        } label: {
            Image(image).resizable().scaledToFit().frame(width: size, height: size)
                .frame(width: 40, height: 44).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier("douyin.messages.composer." + action.rawValue)
        .disabled(model.working || !active)
    }
}

private struct DYChatEmojiPanel: View {
    @ObservedObject private var store = DYEmojiStore.shared
    let onInsert: (String) -> Void
    let onDelete: () -> Void
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 8)

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(store.names, id: \.self) { name in
                    Button { onInsert(name) } label: {
                        if let img = store.images[name] {
                            Image(uiImage: img).resizable().scaledToFit()
                                .frame(width: 30, height: 30)
                                .frame(maxWidth: .infinity, minHeight: 40)
                                .contentShape(.rect)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(name)
                }
            }
            .padding(10)
            .padding(.bottom, 36)
        }
        .frame(height: 220)
        .overlay { if store.names.isEmpty { ProgressView() } }
        .overlay(alignment: .bottomTrailing) {
            Button(action: onDelete) {
                Image(systemName: "delete.left").font(.system(size: 18, weight: .regular))
                    .frame(width: 52, height: 36).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular, in: .capsule)
            .padding(8)
            .accessibilityLabel("删除")
            .accessibilityIdentifier("douyin.messages.composer.emoji.delete")
        }
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.messages.composer.emojiPanel")
    }
}

private struct DYChatPhotoConfirm: View {
    struct Item: Identifiable {
        let id = UUID()
        let draft: DYCommentImageDraft
    }
    let image: UIImage
    let sending: Bool
    let onCancel: () -> Void
    let onSend: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Text("发送图片").font(.headline)
            Image(uiImage: image)
                .resizable().scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: 220)
                .clipShape(.rect(cornerRadius: 12))
            HStack(spacing: 12) {
                Button(role: .cancel, action: onCancel) { Text("取消").frame(maxWidth: .infinity) }
                    .buttonStyle(.bordered).controlSize(.large)
                    .disabled(sending)
                Button(action: onSend) {
                    Group { if sending { ProgressView() } else { Text("发送") } }.frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(sending)
                .accessibilityIdentifier("douyin.messages.photo.send")
            }
        }
        .padding(20)
        .accessibilityIdentifier("douyin.messages.photo.confirm")
    }
}
