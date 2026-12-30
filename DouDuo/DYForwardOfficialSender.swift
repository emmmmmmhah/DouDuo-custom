import SwiftUI
import WebKit

/// 分享视频：不再在隐藏的视频页上调用官方分享框的 `confirmSharee`（抖音会把它判为异常并作废登录）。
/// 改为在官方 `/chat` 网页上下文里用官方 IM adapter 发视频卡 messageInfo；官方作品卡构造器找不到或
/// 产出形状不对（itemId 不匹配）时 fail-closed，退回到已验证安全的官方文字通道发「视频链接文字」。
/// 所有路径都只发一次：afterSend 回调、超时、JS 异常只算「未确认」，绝不自动重发、绝不自动换类型再发。
@MainActor
enum DYForwardOfficialSender {
    enum Outcome: Equatable {
        /// 官方 IM adapter 回执确认视频卡已发出
        case cardSent
        /// 官方文字通道（输入框/adapter 文本）已提交链接文字
        case textSent
        /// 视频卡已确认发出，但捎句话没发成功
        case cardSentNoteFailed
        /// 确定没有发出（未执行任何发送请求，或服务端明确拒绝）
        case rejected(String)
        /// 请求已发出但结果不明：绝不再发
        case unconfirmed(String)
    }

    private static let holder: UIView = {
        let v = UIView(frame: CGRect(x: -4, y: -4, width: 1, height: 1))
        v.isUserInteractionEnabled = false
        v.clipsToBounds = true
        v.alpha = 0.01
        return v
    }()
    private static var busy = false

    static func send(contact: DYForwardContact, item: DYAweme, itemURL: URL, note: String,
                     conversationID: String?) async -> Outcome {
        guard !busy else { return .rejected("上一条分享还在发送") }
        guard !item.id.isEmpty, !contact.id.isEmpty else { return .rejected("缺少作品或朋友信息") }
        guard let target = targetID(for: contact) else { return .rejected("朋友信息不完整") }
        guard itemURL.scheme?.lowercased() == "https", itemURL.host == "www.douyin.com" else {
            return .rejected("作品链接不完整")
        }
        guard let window = keyWindow() else { return .rejected("窗口未就绪") }
        busy = true
        defer { busy = false }

        let t0 = Date()
        let previous = DouyinWeb.chatWeb
        let model = DouyinWebModel()
        let web = DouyinWebContainer.instantiate(model: model, zoom: 1, start: URL(string: "https://www.douyin.com/chat")!)
        DouyinWeb.chatWeb = previous
        if holder.superview !== window { window.addSubview(holder) }
        web.frame = CGRect(origin: .zero, size: window.bounds.size)
        holder.addSubview(web)
        defer {
            web.stopLoading()
            web.removeFromSuperview()
            _ = model
        }

        guard await DYChatOpener.waitForIM(web, timeoutMS: 20000) else {
            DYLiveModel.log("DDFORWARD chat not-ready ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
            return await fallbackText(itemURL: itemURL, note: note, conversationID: conversationID,
                                      web: nil, target: target, contact: contact)
        }
        _ = try? await web.evaluateJavaScript(DYForwardWebModel.officialRuntimeJS)
        // 官方 IM 模块是按需加载的：轮询到 adapter 就绪，但不无限等
        var adapterReady = false
        for _ in 0..<50 {
            if let ok = (try? await web.evaluateJavaScript("!!(window.__ddOfficialIM && window.__ddOfficialIM())")) as? NSNumber, ok.boolValue {
                adapterReady = true; break
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
        guard adapterReady else {
            DYLiveModel.log("DDFORWARD chat no-adapter ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
            return await fallbackText(itemURL: itemURL, note: note, conversationID: conversationID,
                                      web: web, target: target, contact: contact)
        }
        // 照官方点会话的入口切到目标会话（失败不致命，adapter 也能按 uid 发）
        if let conv = conversationID, !conv.isEmpty, contact.kind == 2 {
            _ = try? await web.callAsyncJavaScript(DYChatWebSender.openJS,
                                                    arguments: ["id": "conversation:" + conv], contentWorld: .page)
        }

        let card = cardPayload(item: item)
        let cardJSON = (try? JSONSerialization.data(withJSONObject: card))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let state: String
        do {
            let raw = try await web.callAsyncJavaScript(Self.cardSendJS, arguments: [
                "cardJSON": cardJSON, "kindArg": contact.kind, "targetIDArg": target.id,
                "noteArg": note, "convIDArg": conversationID ?? "",
            ], contentWorld: .page) as? String
            state = Self.parseState(raw)
        } catch {
            state = "unconfirmed"
        }
        DYLiveModel.log("DDFORWARD official-card state=\(state) kind=\(contact.kind) ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
        switch state {
        case "sent": return .cardSent
        case "note-rejected", "note-unconfirmed": return .cardSentNoteFailed
        case "rejected": return .rejected("抖音未接受本次转发")
        case "unconfirmed": return .unconfirmed("视频卡未确认")
        case "no-adapter", "no-builder", "no-note-builder":
            // 首选路径确定没有发出任何消息，才允许走文字兜底（同样只发一次）
            return await fallbackText(itemURL: itemURL, note: note, conversationID: conversationID,
                                      web: web, target: target, contact: contact)
        default:
            return .unconfirmed("视频卡未确认")
        }
    }

    // MARK: - 兜底：官方文字通道

    private struct Target {
        let kind: Int
        let id: String
    }

    private static func targetID(for contact: DYForwardContact) -> Target? {
        // 会话 id 形如 "1|<uid>" / "2|<conversationID>"
        let parts = contact.id.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2, let k = Int(parts[0]), k == 1 || k == 2, !parts[1].isEmpty else { return nil }
        return Target(kind: k, id: parts[1])
    }

    private static func fallbackText(itemURL: URL, note: String, conversationID: String?,
                                     web: WKWebView?, target: Target, contact: DYForwardContact) async -> Outcome {
        let text = itemURL.absoluteString + (note.isEmpty ? "" : "\n" + note)
        DYLiveModel.log("DDFORWARD text-fallback kind=\(contact.kind) conv=\(conversationID?.isEmpty == false) web=\(web != nil)")
        if let conv = conversationID, !conv.isEmpty {
            // 作者验证安全的官方 /chat 输入框通道
            let (outcome, _) = await DYChatWebSender.send(text, conversationID: conv, confirm: nil)
            switch outcome {
            case .submitted: return .textSent
            case .notSent(let why): return .rejected("官方文字通道未就绪（\(why)）")
            case .unconfirmed: return .unconfirmed("文字链接未确认")
            }
        }
        guard let web else { return .rejected("没有可用的官方文字通道") }
        let state: String
        do {
            let raw = try await web.callAsyncJavaScript(Self.textSendJS, arguments: [
                "textArg": text, "kindArg": target.kind, "targetIDArg": target.id,
                "convIDArg": conversationID ?? "",
            ], contentWorld: .page) as? String
            state = Self.parseState(raw)
        } catch {
            state = "unconfirmed"
        }
        DYLiveModel.log("DDFORWARD text-adapter state=\(state)")
        switch state {
        case "sent": return .textSent
        case "rejected": return .rejected("抖音未接受文字链接")
        case "no-adapter", "no-builder": return .rejected("官方文字通道不可用")
        default: return .unconfirmed("文字链接未确认")
        }
    }

    private static func parseState(_ raw: String?) -> String {
        guard let raw, let d = raw.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let s = o["state"] as? String else { return "unconfirmed" }
        return s
    }

    private static func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return scene?.windows.first { $0.isKeyWindow } ?? scene?.windows.first
    }

    // MARK: - 卡片字段

    /// 照 706 现有 `sendNative` 拼的卡片字段（itemId、封面、作者等），并补官方网页卡常见字段。
    /// 这里只是给官方构造器的输入；产出必须过 JS 侧的 itemId 形状校验。
    private static func cardPayload(item: DYAweme) -> [String: Any] {
        func urlObject(_ s: String?) -> [String: Any]? {
            guard let s, let u = URL(string: s) else { return nil }
            var path = u.path
            if path.hasPrefix("/obj/") { path.removeFirst(5) } else if path.hasPrefix("/") { path.removeFirst() }
            if let r = path.range(of: "~") { path = String(path[..<r.lowerBound]) }
            if let dot = path.range(of: ".", options: .backwards),
               path.distance(from: dot.lowerBound, to: path.endIndex) <= 5 { path = String(path[..<dot.lowerBound]) }
            return ["uri": path, "url_list": [s]]
        }
        var card: [String: Any] = [
            "aweType": 800,
            "awemeType": 0,
            "itemId": item.id,
            "content_title": item.desc,
            "uid": item.author.uid ?? "",
            "secUID": item.author.secUid ?? "",
            "content_name": item.author.name,
            "share_with_timestamp": 0,
        ]
        if let c = urlObject(item.cover) {
            card["cover_url"] = c
            card["content_thumb"] = c
        } else if let a = urlObject(item.author.avatar) {
            card["content_thumb"] = a
        }
        if item.width > 0, item.height > 0 {
            card["cover_width"] = Int(item.width)
            card["cover_height"] = Int(item.height)
        }
        return card
    }

    // MARK: - JS

    private static let cardSendJS = #"""
    const result = state => JSON.stringify({state: state});
    const official = window.__ddOfficialIM?.();
    if (!official?.adapter || typeof official.adapter.sendMessage !== 'function') return result('no-adapter');
    const kind = kindArg;
    const targetID = targetIDArg;
    const conv = convIDArg || '';
    const hasNote = noteArg.trim().length > 0;
    let textMessage = null;
    if (hasNote) {
      if (!official.buildText) return result('no-note-builder');
      try {
        textMessage = official.buildText({text: noteArg});
        if (!textMessage || JSON.parse(textMessage.content).text !== noteArg) return result('no-note-builder');
      } catch (_) { return result('no-note-builder'); }
    }
    const card = JSON.parse(cardJSON);
    const messageInfo = window.__ddOfficialVideoCard?.(card);
    if (!messageInfo) return result('no-builder');
    const target = kind === 2 ? {conversationId: conv || targetID} : {uid: targetID};
    const sendOne = info => new Promise(resolve => {
      let done = false;
      const finish = state => { if (done) return; done = true; clearTimeout(timer); resolve(state); };
      const timer = setTimeout(() => finish('unconfirmed'), 20000);
      try {
        const pending = official.adapter.sendMessage(Object.assign({}, target, {
          conversationType: kind, messageInfo: info,
          options: {enter_method: 'share_board', beforeSend: () => {}, afterSend: response => {
            const success = response?.[0]?.[0]?.res?.success;
            finish(success === true ? 'sent' : success === false ? 'rejected' : 'unconfirmed');
          }}
        }));
        Promise.resolve(pending).catch(() => finish('unconfirmed'));
      } catch (_) { finish('unconfirmed'); }
    });
    const cardState = await sendOne(messageInfo);
    if (cardState !== 'sent') return result(cardState);
    if (!hasNote) return result('sent');
    const noteState = await sendOne(textMessage);
    return result(noteState === 'sent' ? 'sent' : noteState === 'rejected' ? 'note-rejected' : 'note-unconfirmed');
    """#

    private static let textSendJS = #"""
    const result = state => JSON.stringify({state: state});
    const official = window.__ddOfficialIM?.();
    if (!official?.adapter || typeof official.adapter.sendMessage !== 'function' || !official.buildText) return result('no-adapter');
    let messageInfo;
    try {
      messageInfo = official.buildText({text: textArg});
      if (!messageInfo || JSON.parse(messageInfo.content).text !== textArg) return result('no-builder');
    } catch (_) { return result('no-builder'); }
    const kind = kindArg;
    const target = kind === 2 ? {conversationId: (convIDArg || targetIDArg)} : {uid: targetIDArg};
    return await new Promise(resolve => {
      let done = false;
      const finish = state => { if (done) return; done = true; clearTimeout(timer); resolve(result(state)); };
      const timer = setTimeout(() => finish('unconfirmed'), 20000);
      try {
        const pending = official.adapter.sendMessage(Object.assign({}, target, {
          conversationType: kind, messageInfo: messageInfo,
          options: {enter_method: 'share_board', beforeSend: () => {}, afterSend: response => {
            const success = response?.[0]?.[0]?.res?.success;
            finish(success === true ? 'sent' : success === false ? 'rejected' : 'unconfirmed');
          }}
        }));
        Promise.resolve(pending).catch(() => finish('unconfirmed'));
      } catch (_) { finish('unconfirmed'); }
    });
    """#
}
