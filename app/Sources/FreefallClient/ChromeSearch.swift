import AppKit
import ApplicationServices
import FreefallCore

extension Executor {
    enum QueryKind: String { case chrome, field }

    /// Ephemeral proof of the field which accepted this one type command.
    /// The server must return its identifier on the next input action.
    struct QueryEntry {
        let token = UUID().uuidString
        let pid: pid_t
        let expires: Double
        var kind: QueryKind = .chrome
        let matches: () -> Bool

        func valid(_ proof: String, target: pid_t?, now: Double) -> Bool {
            proof == token && pid == target && now <= expires && matches()
        }
    }

    static func isNativeAddressField(role: String, names: [String], ancestors: [String], top: CGFloat) -> Bool {
        guard ["AXTextField", "AXComboBox", "AXSearchField"].contains(role), ancestors.last == "AXWindow",
              !ancestors.contains(where: { ["AXWebArea", "AXSheet", "AXDialog", "AXPopover"].contains($0) }),
              (0...140).contains(top) else { return false }
        return ancestors.contains("AXToolbar") || chromeAddressBar(bundle: "com.google.Chrome", role: role, names: names)
    }

    static func addressField(_ field: AXNode, pid: pid_t) -> Bool {
        guard field.pid == pid, !field.isSecure, field.enabled, let frame = field.frame,
              NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.google.Chrome" else { return false }
        var roles = [String]()
        var parent = field.parent
        while let node = parent, roles.count < 18 {
            let role = node.role
            guard !role.isEmpty, node.pid == pid else { return false }
            roles.append(role)
            if role == "AXWebArea" { return false }
            if role == "AXWindow" {
                guard let window = node.frame, node.subrole != "AXDialog" else { return false }
                return isNativeAddressField(role: field.role, names: [field.title, field.label, field.identifier],
                                            ancestors: roles, top: frame.minY - window.minY)
            }
            parent = node.parent
        }
        return false
    }

    // AXSelectedText can change only the displayed text in the omnibox.
    // Deliver a real edit to Chrome so its navigation model sees the query.
    static func chromeReplacement(_ text: String, value: String, selection: NSRange?) -> Bool {
        !text.isEmpty && text.utf8.count <= 2048 &&
        !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) &&
        (value.isEmpty || selection == NSRange(location: 0, length: value.utf16.count))
    }

    func typeChromeAddress(_ text: String, app: AXNode, planned: [OSEvent]) -> ExecOutcome? {
        guard mode == .background, held.isEmpty, !planned.isEmpty,
              planned.allSatisfy({ $0.kind == .unicode && $0.flags == 0 }),
              NSRunningApplication(processIdentifier: app.pid)?.bundleIdentifier == "com.google.Chrome",
              let field = app.focused, Self.addressField(field, pid: app.pid),
              let before = field.value,
              Self.chromeReplacement(text, value: before, selection: AXTextField(field).readRange()),
              let current = app.focused, CFEqual(current.element, field.element) else { return nil }
        let t = clock.now()
        do { try postAll(planned, to: .process(app.pid)) }
        catch { return ExecOutcome(ok: false, error: "\(error)", via: "pid-events") }
        guard waitForAXValue(AXTextField(field), matching: { $0 == text }) != nil else {
            return ExecOutcome(ok: false, error: "replacement_unverified", via: "pid-events", planned: planned)
        }
        let result = ExecOutcome(ok: true, via: "pid-events", postedAt: t, planned: planned)
        return bindQueryEntry(text, app: app, field: field, result: result)
    }

    static func editable(role: String, subrole: String) -> Bool {
        AXNode.textRoles.contains(role) && !AXSearch.isSecure(role: role, subrole: subrole)
    }

    private static func queryField(_ field: AXNode, pid: pid_t) -> (QueryKind, [String])? {
        guard field.pid == pid, field.enabled, !field.isSecure,
              let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return nil }
        if bundle == "com.google.Chrome", addressField(field, pid: pid) { return (.chrome, []) }
        let names = [field.title, field.label, field.identifier, field.string("AXPlaceholderValue") ?? "",
                     field.string(kAXHelpAttribute) ?? ""].filter { !$0.isEmpty }
        guard editable(role: field.role, subrole: field.subrole),
              names.joined().count <= 512 else { return nil }
        var parent = field.parent
        for _ in 0..<32 {
            guard let node = parent, node.pid == pid, !node.role.isEmpty,
                  !ElementContext.isDialog(role: node.role, subrole: node.subrole, title: ""),
                  node.role != "AXPopover" else { return nil }
            if node.role == "AXWindow" { return (.field, names) }
            parent = node.parent
        }
        return nil
    }

    static func canRecheckEntry(age: Double, bound: ProcessIdentity?, process: ProcessIdentity,
                                frontmost: @autoclosure () -> pid_t?) -> Bool {
        age <= 45 || (age <= 120 && bound == process && frontmost() == process.pid)
    }

    func bindQueryEntry(_ text: String, app: AXNode, field: AXNode?, result: ExecOutcome) -> ExecOutcome {
        guard mode == .background, held.isEmpty, result.ok, !text.isEmpty, text.utf8.count <= 2048,
              let field, let process = ProcessIdentity.of(app.pid),
              let (kind, names) = Self.queryField(field, pid: process.pid),
              let focused = app.focused, CFEqual(focused.element, field.element),
              let value = focused.value, value == text || (kind == .field && value == text + "\n") else { return result }
        // A read timeout alone can last 60s. Beyond the normal 45s, only
        // accept an exact recheck in the same foreground task window.
        let entered = clock.now()
        let entry = QueryEntry(pid: process.pid, expires: entered + 120, kind: kind) { [weak self] in
            guard let self, Self.canRecheckEntry(age: self.clock.now() - entered, bound: self.backgroundTarget,
                                                process: process, frontmost: Apps.frontmost?.processIdentifier),
                  ProcessIdentity.stillBound(process, current: ProcessIdentity.of(process.pid)),
                  let current = app.focused, CFEqual(current.element, field.element),
                  let (currentKind, currentNames) = Self.queryField(current, pid: process.pid),
                  currentKind == kind, currentNames == names, current.value == value,
                  let last = app.focused, CFEqual(last.element, field.element) else { return false }
            return true
        }
        queryEntry = entry
        var out = result
        if kind == .chrome {
            out.observed["chrome_search"] = entry.token
        } else {
            out.observed["query_return"] = entry.token
            out.observed["query_kind"] = kind.rawValue
            out.observed["query_names"] = names.joined(separator: " ")
        }
        return out
    }

    /// Never fall back to an unbound Return after focus, text or process changes.
    func submitQuery(_ command: Command, proof: String, stillRunning: () -> Bool) -> ExecOutcome {
        let entry = queryEntry
        queryEntry = nil
        guard selectedAll == nil else { return ExecOutcome(ok: false, error: "search_focus_changed", via: "none") }
        var planHeld = held
        guard mode == .background, held.isEmpty, case .press(let keys) = command, keys == ["return"],
              let entry, let events = try? EventPlanner.plan(command, mapping: nil, held: &planHeld),
              entry.valid(proof, target: targetPID(at: nil), now: clock.now()), stillRunning() else {
            return ExecOutcome(ok: false, error: "search_focus_changed", via: "none")
        }
        let time = clock.now()
        do { try postAll(events, to: .process(entry.pid)) }
        catch { return ExecOutcome(ok: false, error: "\(error)", via: "pid-events") }
        var observed = ["target": entry.kind == .chrome ? "chrome-address-bar" : "query-field"]
        // A retained value is ambiguous: the app may keep the text after
        // submission or may have ignored Return. Require a visual check.
        if entry.kind == .field {
            axTypeSleep(150_000)
            if stillRunning(), entry.matches() { observed["input_unchanged"] = "true" }
        }
        return ExecOutcome(ok: true, via: "pid-events", postedAt: time, observed: observed, planned: events)
    }
}
