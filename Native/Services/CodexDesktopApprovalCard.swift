import AppKit
import ApplicationServices

enum CodexDesktopApprovalCard {
    private static let allowButtons: Set<String> = [
        "allow", "allow once", "allow this conversation", "always allow", "approve",
        "허용", "한 번 허용", "한 번만 허용", "이 대화에서 허용", "이 대화 허용", "항상 허용", "승인"
    ]
    private static let denyButtons: Set<String> = [
        "deny", "decline", "don't allow", "do not allow", "cancel",
        "거부", "허용 안 함", "허용하지 않음", "취소"
    ]

    static func isApproval(text: [String], buttons: [String]) -> Bool {
        let actions = Set(buttons.map(normalize))
        guard !actions.isDisjoint(with: allowButtons), !actions.isDisjoint(with: denyButtons) else { return false }
        return text.contains(where: isApprovalQuestion) || isApprovalQuestion(text.joined(separator: " "))
    }

    static func isAllowButton(_ title: String) -> Bool {
        allowButtons.contains(normalize(title))
    }

    private static func isApprovalQuestion(_ text: String) -> Bool {
        let title = normalize(text)
        guard title.contains("?") || title.hasSuffix("？") else { return false }
        if title.hasPrefix("allow chatgpt to use ") || title.hasPrefix("allow codex to use ") { return true }
        if title.hasPrefix("allow "), title.contains(" to run ") { return true }
        return title.contains("허용") && (title.contains("사용") || title.contains("실행"))
    }

    private static func normalize(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }
}

// The desktop's accessibility tree supplies only visible pending controls.
// A Guardian review by itself does not have an allow and deny card.
actor CodexDesktopApprovalCardMonitor {
    private static let webAreaRole = "AXWebArea"
    private var seen = Set<CFHashCode>()
    private var checkedAt: ContinuousClock.Instant?
    private var reportedMissingAccess = false
    private var reportedAvailable = false

    func hasNewCard(
        activelyWorking: Bool = true,
        processID: pid_t? = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex").first?.processIdentifier
    ) -> Bool {
        let now = ContinuousClock.now
        let interval: Duration = .seconds(activelyWorking ? 1 : 6)
        if let checkedAt, checkedAt.duration(to: now) < interval { return false }
        checkedAt = now
        guard let processID else {
            seen.removeAll()
            return false
        }
        guard AXIsProcessTrusted() else {
            if !reportedMissingAccess {
                LinkDeckDiagnosticLog.shared.record("codex.approval_card_monitor", outcome: "accessibility_required")
                reportedMissingAccess = true
            }
            return false
        }
        let app = AXUIElementCreateApplication(processID)
        AXUIElementSetMessagingTimeout(app, 0.12)
        guard let windows = elements(app, kAXWindowsAttribute, limit: 3) else { return false }
        if !reportedAvailable {
            LinkDeckDiagnosticLog.shared.record("codex.approval_card_monitor", outcome: "available")
            reportedAvailable = true
        }

        let deadline = now.advanced(by: .milliseconds(220))
        var cards = Set<CFHashCode>()
        for window in windows where ContinuousClock.now < deadline {
            let root = webArea(in: window, deadline: deadline) ?? window
            let buttons = approvalButtons(in: root, deadline: deadline)
            for button in buttons where ContinuousClock.now < deadline {
                if let card = cardContainer(for: button, deadline: deadline) { cards.insert(CFHash(card)) }
            }
        }
        let isNew = !cards.isSubset(of: seen)
        if ContinuousClock.now < deadline { seen = cards }
        else { seen.formUnion(cards) }
        return isNew
    }

    private func webArea(in root: AXUIElement, deadline: ContinuousClock.Instant) -> AXUIElement? {
        var queue = [root]
        var offset = 0
        while offset < min(25, queue.count), ContinuousClock.now < deadline {
            let next = queue[offset]
            offset += 1
            if role(next) == Self.webAreaRole { return next }
            queue.append(contentsOf: elements(next, kAXChildrenAttribute, limit: 12) ?? [])
        }
        return nil
    }

    private func approvalButtons(in root: AXUIElement, deadline: ContinuousClock.Instant) -> [AXUIElement] {
        var matches: [AXUIElement] = []
        var supportsSearch = false
        for query in ["Allow", "Approve", "허용", "승인"] where ContinuousClock.now < deadline {
            let predicate: [String: Any] = [
                "AXSearchKey": "AXButtonSearchKey", "AXSearchText": query,
                "AXDirection": "AXDirectionNext", "AXResultsLimit": 12, "AXVisibleOnly": true
            ]
            var result: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(
                root, "AXUIElementsForSearchPredicate" as CFString, predicate as CFDictionary, &result
            ) == .success {
                supportsSearch = true
                matches.append(contentsOf: (result as? [AXUIElement]) ?? [])
            }
        }
        if !supportsSearch { matches = descendants(of: root, limit: 100, deadline: deadline) }
        return matches.filter {
            ContinuousClock.now < deadline && role($0) == kAXButtonRole
                && CodexDesktopApprovalCard.isAllowButton(label($0))
        }
    }

    private func cardContainer(for button: AXUIElement, deadline: ContinuousClock.Instant) -> AXUIElement? {
        var parent = elementValue(button, kAXParentAttribute)
        for _ in 0..<4 {
            guard let container = parent, ContinuousClock.now < deadline else { break }
            let containerRole = role(container)
            if containerRole == Self.webAreaRole || containerRole == kAXWindowRole { break }
            var text: [String] = []
            var buttons: [String] = []
            for child in descendants(of: container, limit: 28, deadline: deadline) where ContinuousClock.now < deadline {
                switch role(child) {
                case kAXButtonRole:
                    if (value(child, kAXEnabledAttribute) as? Bool) != false { buttons.append(label(child)) }
                case kAXStaticTextRole, "AXHeading": text.insert(label(child), at: 0)
                default: break
                }
            }
            if CodexDesktopApprovalCard.isApproval(text: text, buttons: buttons) { return container }
            parent = elementValue(container, kAXParentAttribute)
        }
        return nil
    }

    private func descendants(of root: AXUIElement, limit: Int, deadline: ContinuousClock.Instant) -> [AXUIElement] {
        var visited: [AXUIElement] = []
        var pending = [root]
        while let next = pending.popLast(), visited.count < limit, ContinuousClock.now < deadline {
            visited.append(next)
            pending.append(contentsOf: elements(next, kAXChildrenAttribute, limit: 20) ?? [])
        }
        return visited
    }

    private func elements(_ element: AXUIElement, _ attribute: String, limit: Int) -> [AXUIElement]? {
        var array: CFArray?
        guard AXUIElementCopyAttributeValues(element, attribute as CFString, 0, limit, &array) == .success else { return nil }
        return array as? [AXUIElement]
    }

    private func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success else { return nil }
        return result
    }

    private func elementValue(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let result = value(element, attribute), CFGetTypeID(result) == AXUIElementGetTypeID() else { return nil }
        return (result as! AXUIElement)
    }

    private func role(_ element: AXUIElement) -> String? {
        value(element, kAXRoleAttribute) as? String
    }

    private func label(_ element: AXUIElement) -> String {
        for attribute in [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute] {
            if let title = value(element, attribute) as? String, !title.isEmpty { return title }
        }
        return ""
    }
}
