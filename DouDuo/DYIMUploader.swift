import Foundation
import CryptoKit

/// 抖音 IM 富媒体上传（VOD）：文件附件走 `public_file_config` 的 STS + `FileType=object` + GCM。
/// 官方 PC 上传器直接传 FileType=audio 会被服务端拒（30402），所以语音文件复用 object/uploadFile 通道：
///   1. GET https://www.douyin.com/aweme/v1/web/im/upload/config/v2（经 DYNativeIM 的网页签名 XHR）取 STS
///   2. VOD ApplyUploadInner（AWS4，service=vod）拿 TOS 上传节点
///   3. POST https://<UploadHost>/upload/v1/<StoreUri> 传字节（Content-CRC32）
///   4. VOD CommitUploadInner 拿 Encryption.Uri / SecretKey / SourceMd5
/// STS、session key 只在内存里用，不落盘、不打日志。
struct DYIMUploadedFile: Equatable {
    let uri: String
    let skey: String
    let md5: String
    let name: String
    let dataSize: Int
    let format: String

    /// 文件附件 content（IM_FILE = 6，aweType 15001）。
    var fileContent: [String: Any] {
        [
            "aweType": 15001,
            "name": name,
            "data_size": dataSize,
            "md5": md5,
            "skey": skey,
            "uri": uri,
            "format": format,
        ]
    }

    /// 加密语音 content（IM_ENCRYPT_VOICE = 109）。字段照 voice_tr.py 的语音结构：
    /// resource_url {uri, url_list, skey}、tkey、duration（毫秒）、skey。
    func voiceContent(durationMS: Int) -> [String: Any] {
        [
            "aweType": 0,
            "resource_url": [
                "uri": uri,
                "url_list": [] as [String],
                "skey": skey,
            ],
            "tkey": uri,
            "duration": durationMS,
            "skey": skey,
            "is_voice": true,
        ]
    }
}

enum DYIMUploadError: LocalizedError {
    case malformed(String)
    case server(String)

    var errorDescription: String? {
        switch self {
        case .malformed(let s): "上传返回数据不完整（\(s)）"
        case .server(let s): "上传失败：\(s)"
        }
    }
}

@MainActor
enum DYIMUploader {
    static let vodHost = "vod-cn-north-1.bytevcloudapi.com"
    static let vodVersion = "2020-11-19"
    static let region = "cn-north-1"
    static let service = "vod"
    static let maxBytes = 10 * 1024 * 1024

    private struct STS {
        let accessKeyID: String
        let secretAccessKey: String
        let sessionToken: String
        let spaceName: String
    }

    /// 上传一个文件附件（≤10MB）并返回 `{uri, skey, md5, ...}`。语音也用这条通道。
    /// 只发一轮请求，失败不重试。
    static func uploadFile(data: Data, fileName: String, userID: String) async throws -> DYIMUploadedFile {
        guard !data.isEmpty else { throw DYIMUploadError.malformed("空文件") }
        guard data.count <= maxBytes else { throw DYIMUploadError.server("文件超过 10MB，抖音不收") }
        let config = try await DYNativeIM.shared.imUploadConfig()
        guard let raw = config["public_file_config"] as? [String: Any] else {
            throw DYIMUploadError.malformed("缺 public_file_config")
        }
        let sts = try parseSTS(raw)
        let node = try await applyUpload(sts: sts, size: data.count)
        try await uploadSource(node: node, data: data, userID: userID)
        let item = try await commitUpload(sts: sts, node: node)
        let enc = item["Encryption"] as? [String: Any] ?? [:]
        let uri = (enc["Uri"] as? String) ?? (item["Uri"] as? String) ?? (item["uri"] as? String) ?? ""
        let skey = (enc["SecretKey"] as? String) ?? (item["SecretKey"] as? String) ?? ""
        let md5 = (enc["SourceMd5"] as? String) ?? (item["SourceMd5"] as? String) ?? ""
        guard !uri.isEmpty else { throw DYIMUploadError.malformed("commit 缺 Uri") }
        let ext = (fileName as NSString).pathExtension.lowercased()
        return DYIMUploadedFile(uri: uri, skey: skey, md5: md5, name: fileName,
                                dataSize: data.count, format: ext.isEmpty ? "m4a" : ext)
    }

    private static func parseSTS(_ raw: [String: Any]) throws -> STS {
        func pick(_ keys: [String]) -> String {
            for k in keys { if let v = raw[k] as? String, !v.isEmpty { return v } }
            if let n = raw["space_name"] as? NSNumber { return n.stringValue }
            return ""
        }
        let ak = pick(["access_key_id", "AccessKeyID", "AccessKeyId"])
        let sk = pick(["secret_access_key", "SecretAccessKey"])
        let token = pick(["session_token", "SessionToken"])
        let space = pick(["space_name", "SpaceName"])
        guard !ak.isEmpty, !sk.isEmpty, !token.isEmpty, !space.isEmpty else {
            throw DYIMUploadError.malformed("上传凭证字段不完整")
        }
        return STS(accessKeyID: ak, secretAccessKey: sk, sessionToken: token, spaceName: space)
    }

    private struct UploadNode {
        let storeURI: String
        let auth: String
        let uploadHost: String
        let sessionKey: String
        let extraHeaders: [String: String]
    }

    private static func signedVodRequest(method: String, query: [String: String], body: Data?, sts: STS) -> URLRequest {
        let date = DYAWS4.amzDate(Date())
        var headers = ["X-Amz-Date": date, "x-amz-security-token": sts.sessionToken]
        if let body { headers["X-Amz-Content-Sha256"] = DYAWS4.sha256Hex(body) }
        headers["Authorization"] = DYAWS4.authorization(
            method: method, path: "/", query: query, headers: headers,
            accessKeyID: sts.accessKeyID, secretAccessKey: sts.secretAccessKey,
            region: region, service: service, amzDate: date)
        var req = URLRequest(url: URL(string: "https://\(vodHost)/?\(DYAWS4.canonicalQuery(query))")!)
        req.httpMethod = method
        req.timeoutInterval = 60
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        req.setValue("https://www.douyin.com", forHTTPHeaderField: "Origin")
        req.setValue("https://www.douyin.com/", forHTTPHeaderField: "Referer")
        req.setValue(DouyinWeb.userAgent, forHTTPHeaderField: "User-Agent")
        if let body {
            req.httpBody = body
            req.setValue("text/plain;charset=UTF-8", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    private static func applyUpload(sts: STS, size: Int) async throws -> UploadNode {
        let query = [
            "Action": "ApplyUploadInner", "Version": vodVersion, "SpaceName": sts.spaceName,
            "FileType": "object", "IsInner": "1", "NeedFallback": "true",
            "FileSize": String(size), "OpenGcmEnc": "true",
        ]
        let req = signedVodRequest(method: "GET", query: query, body: nil, sts: sts)
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DYIMUploadError.server("ApplyUploadInner HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        let result = root["Result"] as? [String: Any] ?? [:]
        let addr = result["InnerUploadAddress"] as? [String: Any] ?? [:]
        guard let node = (addr["UploadNodes"] as? [[String: Any]])?.first,
              let store = (node["StoreInfos"] as? [[String: Any]])?.first,
              let storeURI = store["StoreUri"] as? String, !storeURI.isEmpty,
              let auth = store["Auth"] as? String, !auth.isEmpty,
              let host = node["UploadHost"] as? String, !host.isEmpty,
              let sessionKey = node["SessionKey"] as? String, !sessionKey.isEmpty else {
            let err = (root["ResponseMetadata"] as? [String: Any])?["Error"] as? [String: Any]
            let msg = (err?["Message"] as? String) ?? (err?["Code"] as? String) ?? "缺少上传节点"
            throw DYIMUploadError.server("ApplyUploadInner：\(msg)")
        }
        var extra: [String: String] = [:]
        if let h = node["UploadHeader"] as? [String: Any] {
            for (k, v) in h { if let s = v as? String { extra[k] = s } }
        }
        return UploadNode(storeURI: storeURI, auth: auth, uploadHost: host, sessionKey: sessionKey, extraHeaders: extra)
    }

    private static func uploadSource(node: UploadNode, data: Data, userID: String) async throws {
        // 语音 ≤60 秒 AAC 远小于 3MB 直传上限；超过直传上限也不做分片，明确报错
        guard data.count <= 3 * 1024 * 1024 else {
            throw DYIMUploadError.server("语音文件超过直传上限 3MB")
        }
        var req = URLRequest(url: URL(string: "https://\(node.uploadHost)/upload/v1/\(node.storeURI)")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 120
        req.setValue(node.auth, forHTTPHeaderField: "Authorization")
        req.setValue(DYAWS4.encode(userID), forHTTPHeaderField: "X-Storage-U")
        req.setValue(DYCRC32.hex(data), forHTTPHeaderField: "Content-CRC32")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue("https://www.douyin.com", forHTTPHeaderField: "Origin")
        req.setValue("https://www.douyin.com/", forHTTPHeaderField: "Referer")
        req.setValue(DouyinWeb.userAgent, forHTTPHeaderField: "User-Agent")
        for (k, v) in node.extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = data
        let (payload, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let root = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]
        let code = (root?["code"] as? NSNumber)?.intValue
        guard (200..<300).contains(status), code == nil || code == 2000 else {
            throw DYIMUploadError.server("TOS 上传失败 HTTP \(status) code \(code.map(String.init) ?? "-")")
        }
    }

    private static func commitUpload(sts: STS, node: UploadNode) async throws -> [String: Any] {
        let bodyObject: [String: Any] = ["SessionKey": node.sessionKey, "Functions": [] as [Any]]
        let body = try JSONSerialization.data(withJSONObject: bodyObject, options: [.sortedKeys])
        let query = ["Action": "CommitUploadInner", "Version": vodVersion, "SpaceName": sts.spaceName]
        let req = signedVodRequest(method: "POST", query: query, body: body, sts: sts)
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DYIMUploadError.server("CommitUploadInner HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        let result = root["Result"] as? [String: Any] ?? [:]
        if let first = (result["Results"] as? [[String: Any]])?.first { return first }
        if !result.isEmpty { return result }
        let err = (root["ResponseMetadata"] as? [String: Any])?["Error"] as? [String: Any]
        let msg = (err?["Message"] as? String) ?? (err?["Code"] as? String) ?? "缺少提交结果"
        throw DYIMUploadError.server("CommitUploadInner：\(msg)")
    }
}
