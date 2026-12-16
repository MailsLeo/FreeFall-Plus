import AppKit
import CoreImage
import FreefallCore
import Testing
@testable import FreefallClient

@Suite struct ScreenPrivacyTests {
    @Test func excludesHelpersAndLocalizedApps() {
        for id in ["com.tencent.xinWeChat", "com.agilebits.onepassword7.helper", "com.apple.Passwords",
                   "com.apple.notificationcenterui", "com.bitwarden.desktop", "org.keepassxc.keepassxc"] {
            #expect(ScreenPrivacy.excluded(bundleID: id, name: nil))
        }
        #expect(ScreenPrivacy.excluded(bundleID: nil, name: "微信"))
        #expect(!ScreenPrivacy.excluded(bundleID: "com.apple.PasswordsExample", name: "Example"))
    }

    @Test func redactsTextAndAccessibilityValues() {
        for s in ["验证码 349105", "token@example.com", "手机号 138 1234 5678", "4111 1111 1111 1111",
                  "Password: sample", "sk-test_only_1234567890", "11010119900101001X"] {
            #expect(ScreenPrivacy.redact(s).contains("[已遮挡]"))
        }
        let weather = "示例市 2026年12月17日 12～14°C"
        #expect(ScreenPrivacy.redact(weather) == weather)
        let field = AXElementInfo(role: "AXTextField", title: "密码", value: "sample", x: 2, y: 3, w: 45, h: 20)
        #expect(ScreenPrivacy.sanitized(field).value == nil)
    }

    @Test func visionBlacksOutOnlyTheSensitiveLine() throws {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 700, pixelsHigh: 240,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSColor.white.setFill()
        CGRect(x: 0, y: 0, width: 700, height: 240).fill()
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 40), .foregroundColor: NSColor.black]
        ("Verification code 349105" as NSString).draw(at: CGPoint(x: 40, y: 145), withAttributes: attrs)
        ("Sample City weather" as NSString).draw(at: CGPoint(x: 40, y: 35), withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()
        let context = CIContext()
        let input = try #require(bitmap.cgImage)
        let safe = try #require(ScreenPrivacy.protectedImage(CIImage(cgImage: input), context: context,
            fields: [CGRect(x: 580, y: 50, width: 60, height: 40)]))
        var pixels = [UInt8](repeating: 0, count: 700 * 240 * 4)
        context.render(safe, toBitmap: &pixels, rowBytes: 700 * 4, bounds: safe.extent,
                       format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        func isDark(_ x: Int, _ y: Int) -> Bool { pixels[(700 * (239 - y) + x) * 4] < 25 }
        #expect((60...460).allSatisfy { isDark($0, 168) })
        #expect(isDark(610, 70))
        #expect(!isDark(480, 70))
        #expect((60...310).contains { !isDark($0, 60) })
    }

    @MainActor @Test func idleConnectionAndCancelledStartupDoNotStream() throws {
        var config = SessionConfig()
        config.captureOnRequest = true
        let s = ClientSession(config: config)
        defer { s.close() }
        #expect(s.capabilities.contains("capture.on_request"))
        s.opened()
        s.publishState()
        #expect(s.capturer == nil && s.lastState == nil)
        s.captureRequest(CaptureRequest(id: "new", active: true))
        let source = try #require(s.capturer)
        s.captureRequest(CaptureRequest(id: "old", active: false))
        #expect(!source.stopped)
        s.captureRequest(CaptureRequest(id: "new", active: false))
        #expect(source.stopped && s.capturer == nil && s.activeCaptureID == nil)
        s.startCapture()
        #expect(s.capturer == nil)
    }
}

extension ScreenPrivacyTests {
    @Test func backgroundClicksCannotFallThroughOrFollowAReusedPID() {
        let target = ProcessIdentity(pid: 111, startSec: 10, startUsec: 5)
        let other = ProcessIdentity(pid: 111, startSec: 11, startUsec: 5)
        let bounds = [(x: 40.0, y: 20.0, w: 100.0, h: 80.0)]
        #expect(Executor.boundPID(target, current: target, point: CGPoint(x: 80, y: 40), windows: bounds) == target.pid)
        #expect(Executor.boundPID(target, current: target, point: .zero, windows: bounds) == nil)
        #expect(Executor.boundPID(target, current: other, point: nil, windows: bounds) == nil)
        #expect(Executor.boundPID(target, current: nil, point: nil, windows: []) == nil)
    }

    @MainActor @Test func openingAppReplacesDesktopStreamAndKeepsRedaction() throws {
        var config = SessionConfig()
        config.captureOnRequest = true
        let s = ClientSession(config: config)
        defer { s.close() }
        s.captureRequest(CaptureRequest(id: "test", active: true))
        let desktop = try #require(s.capturer)
        let cmd = WireCommand(cmdID: "c1", line: "open Example")
        s.inFlight = cmd
        var out = ExecOutcome(ok: true, via: "workspace", observed: ["open": "app"])
        let target = ProcessIdentity(pid: 123, startSec: 1, startUsec: 0)
        out.openedProcess = target
        s.finish(cmd, out)
        let source = try #require(s.capturer)
        #expect(desktop.stopped)
        #expect(source.options.guardsFrames)
        #expect(source.options.protectedTarget == target)
        #expect(source.options.targetApp == "123")
        #expect(s.latest == nil && s.frames.isEmpty)
        s.captureRequest(CaptureRequest(id: "test", active: false))
        #expect(source.stopped && s.taskTarget == nil)
    }
}
