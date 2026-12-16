import Foundation
import FreefallCore

public enum VoiceProbe {
    /// Uses the same adapter as push-to-talk. Only the bundled fixture is reachable here.
    public static func check(_ service: VoiceService, key: String,
                             bundle: Bundle = .main) async -> String? {
        guard let file = bundle.path(forResource: "VoiceCheck", ofType: "wav"),
              service.endpoint?.base == service.base,
              let cmd = try? BrainLaunch.pythonCommand(
                ["-m", "freefall.audio.online", service.spec, file],
                install: BrainProcess.readInstall(), bundlePath: bundle.bundlePath,
                uvCandidates: BrainProcess.uvCandidates, exists: { FileManager.default.fileExists(atPath: $0) })
        else { return "缺少语音测试组件。" }
        let code = await Task.detached {
            let p = Process(), out = Pipe()
            p.executableURL = URL(fileURLWithPath: cmd.executable)
            p.arguments = cmd.arguments
            p.environment = [VoiceService.keyVariable: key, VoiceService.urlVariable: service.base,
                             "HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin"]
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return "" }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }.value
        switch code {
        case "ok": return nil
        case "network": return "网络或证书错误，或请求超时"
        case "mismatch": return "识别内容与样音不符"
        case "format": return "未收到有效转写结果"
        default: return Int(code).map { CompatibleProbe.status($0) } ?? "语音测试组件运行失败"
        }
    }
}
