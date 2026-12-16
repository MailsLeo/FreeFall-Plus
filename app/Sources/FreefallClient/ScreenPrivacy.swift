import AppKit
import CoreImage
import FreefallCore
import Vision

/// Runs on this Mac before a full-display frame is encoded or queued for transport.
enum ScreenPrivacy {
    private static let bundles = [
        "com.tencent.xinwechat", "com.tencent.wechat", "com.tencent.weworkmac", "com.tencent.qq",
        "com.apple.mobileSMS", "com.apple.iChat", "com.apple.Passwords", "com.apple.keychainaccess",
        "com.apple.SecurityAgent", "com.apple.notificationcenterui", "com.apple.LocalAuthentication.UIAgent",
        "com.agilebits", "com.1password", "com.bitwarden", "com.8bit.bitwarden", "org.keepassxc",
        "com.keepassx", "com.lastpass", "com.dashlane", "com.sinew.enpass", "me.proton.pass",
        "com.phoeniclabs.strongbox", "com.strongboxsafe", "com.authy", "com.callpod.keeper", "com.keepersecurity", "com.tencent.wework", "com.apple.PasswordsMenuBarExtra"
    ].map { $0.lowercased() }
    private static let names: Set<String> = [
        "微信", "企业微信", "wechat", "weixin", "wecom", "qq", "密码", "钥匙串访问", "passwords",
        "keychain access", "bitwarden", "1password", "keepassxc", "keepass", "strongbox", "lastpass",
        "dashlane", "enpass", "proton pass", "keeper", "authy", "notification center", "通知中心"
    ]

    static func excluded(bundleID: String?, name: String?) -> Bool {
        let id = bundleID?.lowercased() ?? ""
        return names.contains(name?.lowercased() ?? "") || bundles.contains { id == $0 || id.hasPrefix($0 + ".") }
    }

    static func excluded(_ app: NSRunningApplication) -> Bool {
        excluded(bundleID: app.bundleIdentifier, name: app.localizedName)
    }

    private static let sensitive = try! NSRegularExpression(pattern: [
        #"(?:密码|口令|验证码|校验码|动态码|密钥|助记词|私钥|恢复码|安全码|身份证号|银行卡号|\b(?:password|passcode|otp|cvv|cvc|verification code|recovery code|api[ _-]?key|access[ _-]?token|secret|bearer)\b)\s*[:：=]?\s*.{0,256}"#,
        #"(?:sk-[a-z0-9_-]{12,}|gh[pousr]_[a-z0-9_]{15,}|github_pat_\S+|AKIA[A-Z0-9]{16}|eyJ[\w-]+\.[\w-]+\.[\w-]+)"#,
        #"[\w.+%-]+\s*[@＠]\s*[\w.-]+\s*\.\s*[a-z]{2,}"#,
        #"(?<!\d)(?:\+?86[- ]?)?1[3-9]\d[- ]?\d{4}[- ]?\d{4}(?!\d)"#,
        #"(?<!\d)(?:\d[ -]?){12,19}[Xx]?(?!\d)"#,
        #"(?<!\d)\d{6}(?!\d)"#
    ].joined(separator: "|"), options: .caseInsensitive)

    static func redact(_ text: String) -> String {
        sensitive.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "[已遮挡]")
    }

    static func sanitized(_ element: AXElementInfo) -> AXElementInfo {
        var e = element
        e.title = e.title.map(redact)
        e.label = e.label.map(redact)
        e.placeholder = e.placeholder.map(redact)
        e.id = e.id.map(redact)
        e.help = e.help.map(redact)
        e.ancestor = e.ancestor.map(redact)
        e.dialog = e.dialog.map(redact)
        let secret = e.role == "AXSecureTextField" || [e.title, e.label, e.placeholder, e.id].contains { $0?.contains("[已遮挡]") == true }
        e.value = secret ? nil : e.value.map(redact)
        return e
    }

    static func secureRects(mapping: Mapping, pid: pid_t? = nil) -> [CGRect] {
        let target = pid.map { NSRunningApplication(processIdentifier: $0) } ?? Apps.frontmost
        guard AXPermission.trusted, let app = target, !excluded(app) else { return [] }
        let root = AXNode.application(pid: app.processIdentifier)
        AXUIElementSetMessagingTimeout(root.element, 0.06)
        guard let node = root.focused, node.isSecure, let f = node.frame else { return [] }
        return CaptureSource.maskRects(windows: [(f.minX, f.minY, f.width, f.height)], mapping: mapping).map {
            CGRect(x: $0[0], y: mapping.shotH - $0[1] - $0[3], width: $0[2], height: $0[3])
        }
    }

    static func protectedImage(_ image: CIImage, context: CIContext, fields: [CGRect]) -> CIImage? {
        guard let input = context.createCGImage(image, from: image.extent) else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = false
        do {
            try VNImageRequestHandler(cgImage: input).perform([request])
        } catch {
            return nil // Never fall back to the unfiltered image.
        }
        guard let lines = request.results else { return nil }
        var masks = fields
        for line in lines {
            guard line.topCandidates(2).contains(where: { redact($0.string) != $0.string }) else { continue }
            masks.append(VNImageRectForNormalizedRect(line.boundingBox, input.width, input.height))
        }
        var output = CIImage(cgImage: input)
        for rect in masks {
            let area = image.extent.intersection(rect.insetBy(dx: -7, dy: -5).integral)
            guard !area.isEmpty else { continue }
            output = CIImage(color: .black).cropped(to: area).composited(over: output)
        }
        return output
    }
}
