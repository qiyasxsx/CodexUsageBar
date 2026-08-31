import AppKit
import ApplicationServices
import Foundation

struct RequestedThreadSettings: Equatable, Codable {
    let model: String
    let effort: String?
    let fast: Bool
}

enum ThreadSettingsControllerError: LocalizedError {
    case accessibilityPermissionRequired
    case desktopUnavailable
    case navigationFailed
    case invalidThreadID
    case currentSettingsUnavailable
    case actionCancelled
    case commandFailed(String)
    case verificationMismatch(String)

    var errorDescription: String? {
        switch self {
        case .accessibilityPermissionRequired:
            return "需要为 CodexUsageBar 开启辅助功能权限，托管已保持 Hold。"
        case .desktopUnavailable:
            return "ChatGPT/Codex Desktop 当前未运行。"
        case .navigationFailed:
            return "无法让 Codex Desktop 定位到目标任务。"
        case .invalidThreadID:
            return "目标任务 ID 无效。"
        case .currentSettingsUnavailable:
            return "无法核验目标任务当前的模型、推理档位或 Fast 状态。"
        case .actionCancelled:
            return "托管已关闭或调度代数已变化，已停止后续界面写入。"
        case let .commandFailed(command):
            return "Codex Desktop 命令未生效：\(command)"
        case let .verificationMismatch(detail):
            return "Codex Desktop 设置核验不一致：\(detail)"
        }
    }
}

protocol ThreadSettingsControlling {
    func apply(
        _ settings: RequestedThreadSettings,
        to threadID: String,
        visibleTitle: String,
        shouldContinue: @escaping @Sendable () -> Bool
    ) async throws
}

extension ThreadSettingsControlling {
    /// Calibration and other explicitly one-shot callers can use the
    /// convenience overload. The governor passes its generation guard to the
    /// required overload so disabling managed mode stops subsequent AX writes.
    func apply(_ settings: RequestedThreadSettings, to threadID: String, visibleTitle: String) async throws {
        try await apply(settings, to: threadID, visibleTitle: visibleTitle, shouldContinue: { true })
    }
}

struct DesktopAppliedSettings: Equatable {
    let model: String?
    let effort: String?
    let serviceTier: String?
    let appliedAt: Date?

    var isFast: Bool? {
        guard let serviceTier else { return nil }
        return serviceTier == "priority" || serviceTier == "fast"
    }

    func matches(
        _ expected: RequestedThreadSettings,
        appliedNoEarlierThan lowerBound: Date,
        noLaterThan upperBound: Date
    ) -> Bool {
        guard let appliedAt,
              appliedAt >= lowerBound,
              appliedAt <= upperBound
        else {
            return false
        }
        return model == expected.model
            && (expected.effort == nil || effort == expected.effort)
            && isFast == expected.fast
    }
}

/// Reads only the three setting fields needed by the governor. It never reads
/// task titles, prompts, responses, credentials, or tool payloads.
protocol DesktopThreadSettingsReading: Sendable {
    func read(threadID: String) throws -> DesktopAppliedSettings
}

final class DesktopThreadSettingsReader: DesktopThreadSettingsReading, @unchecked Sendable {
    private let databaseURL: URL
    private let maximumRolloutBytes: UInt64 = 8 * 1_024 * 1_024

    init(databaseURL: URL? = nil, configURL _: URL? = nil) {
        self.databaseURL = databaseURL
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".codex/state_5.sqlite")
    }

    func read(threadID: String) throws -> DesktopAppliedSettings {
        guard Self.isValidThreadID(threadID) else {
            throw ThreadSettingsControllerError.invalidThreadID
        }
        let sql = "SELECT rollout_path FROM threads WHERE id='\(threadID)' LIMIT 1;"
        let rolloutPath = try query(sql)
        guard !rolloutPath.isEmpty else {
            throw ThreadSettingsControllerError.currentSettingsUnavailable
        }

        guard let applied = try latestAppliedSettings(in: URL(fileURLWithPath: rolloutPath)),
              applied.appliedAt != nil
        else {
            throw ThreadSettingsControllerError.currentSettingsUnavailable
        }
        return applied
    }

    private func query(_ sql: String) throws -> String {
        guard FileManager.default.fileExists(atPath: databaseURL.path) else {
            throw ThreadSettingsControllerError.currentSettingsUnavailable
        }
        let process = Process()
        let output = Pipe()
        let errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = ["-readonly", "-noheader", "-separator", "\t", databaseURL.path, sql]
        process.standardOutput = output
        process.standardError = errors
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            throw ThreadSettingsControllerError.currentSettingsUnavailable
        }
        guard process.terminationStatus == 0 else {
            let text = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            AppLogger.write("settings database read failed: \(String(text.prefix(200)))")
            throw ThreadSettingsControllerError.currentSettingsUnavailable
        }
        return (String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
            .trimmingCharacters(in: .newlines)
    }

    private func latestAppliedSettings(in url: URL) throws -> DesktopAppliedSettings? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let end = try handle.seekToEnd()
        let start = end > maximumRolloutBytes ? end - maximumRolloutBytes : 0
        try handle.seek(toOffset: start)
        let data = try handle.readToEnd() ?? Data()
        var lines = data.split(separator: 10)
        if start > 0, !lines.isEmpty { lines.removeFirst() }

        for line in lines.reversed() {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)),
                  let event = object as? [String: Any],
                  event["type"] as? String == "event_msg",
                  let payload = event["payload"] as? [String: Any],
                  payload["type"] as? String == "thread_settings_applied",
                  let values = payload["thread_settings"] as? [String: Any]
            else {
                continue
            }
            let timestamp = (event["timestamp"] as? String).flatMap(Self.isoFormatter.date(from:))
            return DesktopAppliedSettings(
                model: values["model"] as? String,
                effort: values["reasoning_effort"] as? String,
                serviceTier: values["service_tier"] as? String,
                appliedAt: timestamp
            )
        }
        return nil
    }

    private static func isValidThreadID(_ value: String) -> Bool {
        value.range(of: #"^[0-9a-fA-F-]{36}$"#, options: .regularExpression) != nil
    }

    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}

/// Changes only the visible Desktop composer's settings. Every interaction is
/// anchored to semantic Accessibility roles and labels. There are no screen
/// coordinates, command-menu searches, global config writes, or second owners.
final class DesktopComposerSettingsController: ThreadSettingsControlling, @unchecked Sendable {
    private let lock = NSLock()

    private struct InteractionContext {
        let desktop: NSRunningApplication
        let root: AXUIElement
        let window: AXUIElement
        let sidebarButton: AXUIElement
        let popup: AXUIElement
        let title: String
    }

    private struct OwnedSettingsMenu {
        let root: AXUIElement
    }

    init() {}

    func apply(
        _ settings: RequestedThreadSettings,
        to threadID: String,
        visibleTitle: String,
        shouldContinue: @escaping @Sendable () -> Bool
    ) async throws {
        try await Task.detached(priority: .userInitiated) { [self] in
            try withLock {
                try applySynchronously(
                    settings,
                    to: threadID,
                    visibleTitle: visibleTitle,
                    shouldContinue: shouldContinue
                )
            }
        }.value
    }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func applySynchronously(
        _ requested: RequestedThreadSettings,
        to threadID: String,
        visibleTitle: String,
        shouldContinue: @escaping @Sendable () -> Bool
    ) throws {
        try ensureCanContinue(shouldContinue)
        guard Self.isAccessibilityTrusted(prompt: true) else {
            throw ThreadSettingsControllerError.accessibilityPermissionRequired
        }
        guard let desktop = Self.desktopApplication() else {
            AppLogger.write("Desktop resolver could not identify exactly one supported process")
            throw ThreadSettingsControllerError.desktopUnavailable
        }
        let targetTitle = visibleTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetTitle.isEmpty, targetTitle.count <= 512 else {
            throw ThreadSettingsControllerError.currentSettingsUnavailable
        }
        let previousFrontmost = NSWorkspace.shared.frontmostApplication
        let initialRoot = AXUIElementCreateApplication(desktop.processIdentifier)
        let previousSidebarButton = selectedSidebarButton(in: initialRoot)
        var interactionContext: InteractionContext?

        defer {
            restorePreviousSelection(
                previousSidebarButton: previousSidebarButton,
                previousFrontmost: previousFrontmost,
                context: interactionContext,
                shouldContinue: shouldContinue
            )
        }

        try ensureCanContinue(shouldContinue)
        try navigate(threadID: threadID, shouldContinue: shouldContinue)
        try activate(desktop, shouldContinue: shouldContinue)
        let root = AXUIElementCreateApplication(desktop.processIdentifier)
        guard let window = focusedWindow(root) else {
            throw ThreadSettingsControllerError.navigationFailed
        }
        let sidebarButton = try selectVisibleThread(
            title: targetTitle,
            window: window,
            shouldContinue: shouldContinue
        )
        let popup = try composerPopup(in: window)
        let context = InteractionContext(
            desktop: desktop,
            root: root,
            window: window,
            sidebarButton: sidebarButton,
            popup: popup,
            title: targetTitle
        )
        try verifyStableContext(context, shouldContinue: shouldContinue)
        interactionContext = context

        var current = try readComposerSummary(context: context, shouldContinue: shouldContinue)
        if !Self.choiceMatches(current.model, any: try Self.modelOptionPrefixes(requested.model)) {
            try selectSetting(
                categoryPrefixes: Self.modelCategoryPrefixes,
                optionPrefixes: try Self.modelOptionPrefixes(requested.model),
                context: context,
                shouldContinue: shouldContinue
            )
            current = try readComposerSummary(context: context, shouldContinue: shouldContinue)
        }

        if let effort = requested.effort,
           !Self.choiceMatches(current.effort, any: try Self.effortOptionPrefixes(effort)) {
            try selectSetting(
                categoryPrefixes: Self.effortCategoryPrefixes,
                optionPrefixes: try Self.effortOptionPrefixes(effort),
                context: context,
                shouldContinue: shouldContinue
            )
            current = try readComposerSummary(context: context, shouldContinue: shouldContinue)
        }

        let targetSpeed = requested.fast ? Self.fastOptionPrefixes : Self.standardOptionPrefixes
        if !Self.choiceMatches(current.speed, any: targetSpeed) {
            try selectSetting(
                categoryPrefixes: Self.speedCategoryPrefixes,
                optionPrefixes: targetSpeed,
                context: context,
                shouldContinue: shouldContinue
            )
            current = try readComposerSummary(context: context, shouldContinue: shouldContinue)
        }

        guard Self.choiceMatches(current.model, any: try Self.modelOptionPrefixes(requested.model)) else {
            throw ThreadSettingsControllerError.verificationMismatch("model UI")
        }
        if let effort = requested.effort,
           !Self.choiceMatches(current.effort, any: try Self.effortOptionPrefixes(effort)) {
            throw ThreadSettingsControllerError.verificationMismatch("effort UI")
        }
        guard Self.choiceMatches(current.speed, any: targetSpeed) else {
            throw ThreadSettingsControllerError.verificationMismatch("speed UI")
        }

        AppLogger.write(
            "desktop settings prepared for thread \(threadID): model=\(requested.model), effort=\(requested.effort ?? "unchanged"), fast=\(requested.fast)"
        )
    }

    private func ensureCanContinue(_ shouldContinue: @Sendable () -> Bool) throws {
        guard shouldContinue() else {
            throw ThreadSettingsControllerError.actionCancelled
        }
    }

    private func navigate(
        threadID: String,
        shouldContinue: @Sendable () -> Bool
    ) throws {
        guard Self.isValidThreadID(threadID),
              let url = URL(string: "codex://threads/\(threadID)")
        else {
            throw ThreadSettingsControllerError.invalidThreadID
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [url.absoluteString]
        do {
            try ensureCanContinue(shouldContinue)
            try process.run()
            process.waitUntilExit()
        } catch let error as ThreadSettingsControllerError {
            throw error
        } catch {
            throw ThreadSettingsControllerError.navigationFailed
        }
        guard process.terminationStatus == 0 else {
            throw ThreadSettingsControllerError.navigationFailed
        }
    }

    private func activate(
        _ desktop: NSRunningApplication,
        shouldContinue: @Sendable () -> Bool
    ) throws {
        let root = AXUIElementCreateApplication(desktop.processIdentifier)
        try ensureCanContinue(shouldContinue)
        guard AXUIElementSetAttributeValue(
            root,
            kAXFrontmostAttribute as CFString,
            kCFBooleanTrue
        ) == .success else {
            throw ThreadSettingsControllerError.commandFailed("desktop frontmost")
        }
        if let window = focusedWindow(root) {
            try ensureCanContinue(shouldContinue)
            guard AXUIElementPerformAction(window, kAXRaiseAction as CFString) == .success else {
                throw ThreadSettingsControllerError.commandFailed("desktop window raise")
            }
        }
        try ensureCanContinue(shouldContinue)
        let deadline = Date().addingTimeInterval(5)
        repeat {
            guard !desktop.isTerminated else {
                throw ThreadSettingsControllerError.desktopUnavailable
            }
            desktop.activate(options: [.activateIgnoringOtherApps, .activateAllWindows])
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == desktop.processIdentifier {
                return
            }
            Thread.sleep(forTimeInterval: 0.2)
            try ensureCanContinue(shouldContinue)
        } while Date() < deadline
        AppLogger.write("Desktop remained background after bounded activation retries")
        guard !desktop.isTerminated else {
            throw ThreadSettingsControllerError.desktopUnavailable
        }
        throw ThreadSettingsControllerError.commandFailed("desktop frontmost")
    }

    private func selectVisibleThread(
        title: String,
        window: AXUIElement,
        shouldContinue: @Sendable () -> Bool
    ) throws -> AXUIElement {
        guard let windowFrame = elementFrame(window) else {
            throw ThreadSettingsControllerError.navigationFailed
        }
        let sidebarMaxX = windowFrame.minX + windowFrame.width * 0.26
        let deadline = Date().addingTimeInterval(3)
        var target: AXUIElement?
        repeat {
            try ensureCanContinue(shouldContinue)
            let matches = findElements(window, role: "AXButton") { element in
                guard let frame = self.elementFrame(element),
                      frame.height >= 16,
                      frame.minX >= windowFrame.minX,
                      frame.maxX <= sidebarMaxX + 8
                else {
                    return false
                }
                return self.values(of: element).contains { Self.exactVisibleTitleMatch($0, title: title) }
            }
            if matches.count == 1 {
                // The deep link is the only UUID-bearing navigation step. A
                // title-only AXPress could select another task with the same
                // visible title, so accept only the button Desktop already
                // selected after processing the deep link.
                if boolAttribute(matches[0], kAXSelectedAttribute) == true {
                    target = matches[0]
                    break
                }
            }
            if matches.count > 1 {
                throw ThreadSettingsControllerError.verificationMismatch("目标任务标题不唯一")
            }
            Thread.sleep(forTimeInterval: 0.15)
        } while Date() < deadline

        guard let target else {
            throw ThreadSettingsControllerError.verificationMismatch("目标任务在侧栏不可见")
        }
        guard role(of: target) == "AXButton",
              boolAttribute(target, kAXEnabledAttribute) == true,
              isDescendantOrEqual(target, of: window),
              values(of: target).contains(where: { Self.exactVisibleTitleMatch($0, title: title) })
        else {
            throw ThreadSettingsControllerError.verificationMismatch("目标任务语义控件核验失败")
        }

        guard boolAttribute(target, kAXSelectedAttribute) == true,
              hasExactHeader(title: title, in: window)
        else {
            throw ThreadSettingsControllerError.verificationMismatch("目标任务可见标题核验失败")
        }
        return target
    }

    private func selectedSidebarButton(in root: AXUIElement) -> AXUIElement? {
        guard let window = focusedWindow(root), let frame = elementFrame(window) else { return nil }
        let sidebarMaxX = frame.minX + frame.width * 0.26
        let matches = findElements(window, role: "AXButton") { element in
            guard let elementFrame = self.elementFrame(element),
                  elementFrame.height >= 16,
                  elementFrame.minX >= frame.minX,
                  elementFrame.maxX <= sidebarMaxX + 8
            else {
                return false
            }
            return self.boolAttribute(element, kAXSelectedAttribute) == true
        }
        return matches.count == 1 ? matches[0] : nil
    }

    private func readComposerSummary(
        context: InteractionContext,
        shouldContinue: @Sendable () -> Bool
    ) throws -> ComposerSettingsSummary {
        let menu = try openSettingsMenu(context: context, shouldContinue: shouldContinue)
        defer {
            closeOwnedMenuIfSafe(menu, context: context, shouldContinue: shouldContinue)
        }
        let model = try categoryValue(prefixes: Self.modelCategoryPrefixes, menu: menu.root)
        let effort = try categoryValue(prefixes: Self.effortCategoryPrefixes, menu: menu.root)
        let speed = try categoryValue(prefixes: Self.speedCategoryPrefixes, menu: menu.root)
        return ComposerSettingsSummary(model: model, effort: effort, speed: speed)
    }

    private func selectSetting(
        categoryPrefixes: [String],
        optionPrefixes: [String],
        context: InteractionContext,
        shouldContinue: @Sendable () -> Bool
    ) throws {
        let ownedMenu = try openSettingsMenu(context: context, shouldContinue: shouldContinue)
        var selectionCompleted = false
        defer {
            if !selectionCompleted {
                closeOwnedMenuIfSafe(ownedMenu, context: context, shouldContinue: shouldContinue)
            }
        }

        let categoryItems = menuItems(ownedMenu.root).filter { element in
            values(of: element).contains { Self.matches($0, any: categoryPrefixes) }
        }
        guard categoryItems.count == 1 else {
            throw ThreadSettingsControllerError.verificationMismatch("设置分类不可用或不唯一")
        }
        guard isDescendantOrEqual(categoryItems[0], of: ownedMenu.root) else {
            throw ThreadSettingsControllerError.verificationMismatch("设置分类不属于当前菜单")
        }
        try focusAndReturn(
            categoryItems[0],
            expectedRole: "AXMenuItem",
            requiredAncestor: ownedMenu.root,
            context: context,
            shouldContinue: shouldContinue
        )
        Thread.sleep(forTimeInterval: 0.3)

        let categoryMenus = findElements(categoryItems[0], role: "AXMenu") { element in
            self.menuItems(element).contains { item in
                self.values(of: item).contains { Self.choiceMatches($0, any: optionPrefixes) }
            }
        }
        guard categoryMenus.count == 1 else {
            throw ThreadSettingsControllerError.verificationMismatch("设置子菜单不可用或不唯一")
        }
        let options = menuItems(categoryMenus[0]).filter { element in
            values(of: element).contains { Self.choiceMatches($0, any: optionPrefixes) }
        }
        guard options.count == 1 else {
            throw ThreadSettingsControllerError.verificationMismatch("设置选项不可用或不唯一")
        }
        guard isDescendantOrEqual(categoryMenus[0], of: categoryItems[0]),
              isDescendantOrEqual(options[0], of: categoryMenus[0])
        else {
            throw ThreadSettingsControllerError.verificationMismatch("设置选项不属于当前分类子菜单")
        }
        try focusAndReturn(
            options[0],
            expectedRole: "AXMenuItem",
            requiredAncestor: categoryMenus[0],
            context: context,
            shouldContinue: shouldContinue
        )
        selectionCompleted = true
        Thread.sleep(forTimeInterval: 0.45)
    }

    private func composerPopup(in window: AXUIElement) throws -> AXUIElement {
        guard let region = composerRegion(window: window) else {
            throw ThreadSettingsControllerError.currentSettingsUnavailable
        }
        let matches = findElements(
            window,
            role: "AXPopUpButton",
            maximumDepth: 40,
            maximumCount: 30_000
        ) { element in
            guard let frame = self.elementFrame(element),
                  frame.minX >= region.minX,
                  frame.minY >= region.minY,
                  frame.maxY <= region.maxY + 2
            else {
                return false
            }
            let combined = self.values(of: element).joined(separator: " ").lowercased()
            return combined.contains("sol") || combined.contains("terra")
                || combined.contains("luna") || combined.contains("gpt")
        }
        guard let popup = matches.only,
              boolAttribute(popup, kAXEnabledAttribute) == true
        else {
            throw ThreadSettingsControllerError.verificationMismatch("模型语义控件不可用或不唯一")
        }
        return popup
    }

    private func openSettingsMenu(
        context: InteractionContext,
        shouldContinue: @Sendable () -> Bool
    ) throws -> OwnedSettingsMenu {
        try verifyStableContext(context, shouldContinue: shouldContinue)
        guard settingsMenuCandidates(in: context.window).isEmpty else {
            throw ThreadSettingsControllerError.verificationMismatch("存在非本控制器打开的设置菜单")
        }
        try setFocused(
            context.popup,
            expectedRole: "AXPopUpButton",
            context: context,
            shouldContinue: shouldContinue
        )
        try postVerifiedKey(
            keyCode: 49,
            focusedElement: context.popup,
            expectedRole: "AXPopUpButton",
            requiredAncestor: context.window,
            context: context,
            shouldContinue: shouldContinue
        ) // Space opens the semantic settings menu.

        let deadline = Date().addingTimeInterval(3)
        repeat {
            let candidates = settingsMenuCandidates(in: context.window)
            if let menu = candidates.only {
                return OwnedSettingsMenu(root: menu)
            }
            if candidates.count > 1 {
                throw ThreadSettingsControllerError.verificationMismatch("设置菜单不唯一")
            }
            Thread.sleep(forTimeInterval: 0.1)
        } while Date() < deadline
        let counts = [
            menuItems(context.window).filter { element in self.values(of: element).contains { Self.matches($0, any: Self.modelCategoryPrefixes) } }.count,
            menuItems(context.window).filter { element in self.values(of: element).contains { Self.matches($0, any: Self.effortCategoryPrefixes) } }.count,
            menuItems(context.window).filter { element in self.values(of: element).contains { Self.matches($0, any: Self.speedCategoryPrefixes) } }.count
        ]
        AppLogger.write("settings menu timeout; semantic category counts=\(counts)")
        throw ThreadSettingsControllerError.verificationMismatch("设置菜单打开超时")
    }

    private func settingsMenuCandidates(in window: AXUIElement) -> [AXUIElement] {
        findElements(window, role: "AXMenu") { menu in
            self.categoryMenuItem(prefixes: Self.modelCategoryPrefixes, menu: menu) != nil
                && self.categoryMenuItem(prefixes: Self.effortCategoryPrefixes, menu: menu) != nil
                && self.categoryMenuItem(prefixes: Self.speedCategoryPrefixes, menu: menu) != nil
        }
    }

    private func categoryValue(prefixes: [String], menu: AXUIElement) throws -> String {
        guard let item = categoryMenuItem(prefixes: prefixes, menu: menu),
              let value = values(of: item).compactMap({ Self.value(afterAny: prefixes, in: $0) }).first
        else {
            throw ThreadSettingsControllerError.currentSettingsUnavailable
        }
        return value
    }

    private func categoryMenuItem(prefixes: [String], menu: AXUIElement) -> AXUIElement? {
        menuItems(menu).filter { element in
            values(of: element).contains { Self.matches($0, any: prefixes) }
        }.only
    }

    private func menuItems(_ root: AXUIElement) -> [AXUIElement] {
        findElements(root, role: "AXMenuItem") { _ in true }
    }

    private func focusAndReturn(
        _ element: AXUIElement,
        expectedRole: String,
        requiredAncestor: AXUIElement,
        context: InteractionContext,
        shouldContinue: @Sendable () -> Bool
    ) throws {
        try setFocused(
            element,
            expectedRole: expectedRole,
            context: context,
            shouldContinue: shouldContinue
        )
        try postVerifiedKey(
            keyCode: 36,
            focusedElement: element,
            expectedRole: expectedRole,
            requiredAncestor: requiredAncestor,
            context: context,
            shouldContinue: shouldContinue
        )
    }

    private func setFocused(
        _ element: AXUIElement,
        expectedRole: String,
        context: InteractionContext,
        shouldContinue: @Sendable () -> Bool
    ) throws {
        try verifyStableContext(context, shouldContinue: shouldContinue)
        guard role(of: element) == expectedRole,
              boolAttribute(element, kAXEnabledAttribute) == true,
              isDescendantOrEqual(element, of: context.window)
        else {
            throw ThreadSettingsControllerError.verificationMismatch("写入控件不属于锁定窗口")
        }
        var settable: DarwinBoolean = false
        AXUIElementIsAttributeSettable(element, kAXFocusedAttribute as CFString, &settable)
        try ensureCanContinue(shouldContinue)
        guard settable.boolValue,
              AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
        else {
            throw ThreadSettingsControllerError.commandFailed("menu item focus")
        }
    }

    private func composerRegion(window: AXUIElement) -> CGRect? {
        guard let frame = elementFrame(window) else { return nil }
        return CGRect(
            x: frame.minX + frame.width * 0.25,
            y: frame.minY + frame.height * 0.62,
            width: frame.width * 0.75,
            height: frame.height * 0.38
        )
    }

    private func verifyStableContext(
        _ context: InteractionContext,
        shouldContinue: @Sendable () -> Bool
    ) throws {
        try ensureCanContinue(shouldContinue)
        guard !context.desktop.isTerminated,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == context.desktop.processIdentifier,
              let currentWindow = focusedWindow(context.root),
              CFEqual(currentWindow, context.window),
              role(of: context.sidebarButton) == "AXButton",
              boolAttribute(context.sidebarButton, kAXEnabledAttribute) == true,
              boolAttribute(context.sidebarButton, kAXSelectedAttribute) == true,
              values(of: context.sidebarButton).contains(where: {
                  Self.exactVisibleTitleMatch($0, title: context.title)
              }),
              hasExactHeader(title: context.title, in: context.window),
              role(of: context.popup) == "AXPopUpButton",
              boolAttribute(context.popup, kAXEnabledAttribute) == true,
              isDescendantOrEqual(context.sidebarButton, of: context.window),
              isDescendantOrEqual(context.popup, of: context.window)
        else {
            throw ThreadSettingsControllerError.verificationMismatch("锁定窗口、任务或模型控件已变化")
        }
    }

    private func postVerifiedKey(
        keyCode: CGKeyCode,
        focusedElement: AXUIElement,
        expectedRole: String,
        requiredAncestor: AXUIElement,
        context: InteractionContext,
        shouldContinue: @Sendable () -> Bool
    ) throws {
        guard let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        else {
            throw ThreadSettingsControllerError.commandFailed("keyboard event")
        }

        try verifyStableContext(context, shouldContinue: shouldContinue)
        guard role(of: focusedElement) == expectedRole,
              boolAttribute(focusedElement, kAXEnabledAttribute) == true,
              isDescendantOrEqual(focusedElement, of: context.window),
              isDescendantOrEqual(focusedElement, of: requiredAncestor),
              let actualFocus = focusedUIElement(context.root),
              CFEqual(actualFocus, focusedElement)
        else {
            throw ThreadSettingsControllerError.verificationMismatch("键盘目标焦点已变化")
        }
        try ensureCanContinue(shouldContinue)
        down.postToPid(context.desktop.processIdentifier)
        up.postToPid(context.desktop.processIdentifier)
        Thread.sleep(forTimeInterval: 0.12)
    }

    private func closeOwnedMenuIfSafe(
        _ ownedMenu: OwnedSettingsMenu,
        context: InteractionContext,
        shouldContinue: @Sendable () -> Bool
    ) {
        guard isDescendantOrEqual(ownedMenu.root, of: context.window),
              (try? verifyStableContext(context, shouldContinue: shouldContinue)) != nil
        else {
            return
        }

        var focus = focusedUIElement(context.root)
        if focus.map({ isDescendantOrEqual($0, of: ownedMenu.root) }) != true,
           let item = categoryMenuItem(prefixes: Self.modelCategoryPrefixes, menu: ownedMenu.root) {
            try? setFocused(
                item,
                expectedRole: "AXMenuItem",
                context: context,
                shouldContinue: shouldContinue
            )
            focus = focusedUIElement(context.root)
        }

        guard let focus,
              isDescendantOrEqual(focus, of: ownedMenu.root),
              (try? verifyStableContext(context, shouldContinue: shouldContinue)) != nil,
              let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: false),
              let finalFocus = focusedUIElement(context.root),
              isDescendantOrEqual(finalFocus, of: ownedMenu.root),
              shouldContinue()
        else {
            return
        }
        down.postToPid(context.desktop.processIdentifier)
        up.postToPid(context.desktop.processIdentifier)
        Thread.sleep(forTimeInterval: 0.12)
    }

    private func restorePreviousSelection(
        previousSidebarButton: AXUIElement?,
        previousFrontmost: NSRunningApplication?,
        context: InteractionContext?,
        shouldContinue: @Sendable () -> Bool
    ) {
        guard let context,
              shouldContinue(),
              (try? verifyStableContext(context, shouldContinue: shouldContinue)) != nil
        else {
            return
        }

        if let previousSidebarButton,
           !CFEqual(previousSidebarButton, context.sidebarButton),
           role(of: previousSidebarButton) == "AXButton",
           boolAttribute(previousSidebarButton, kAXEnabledAttribute) == true,
           isDescendantOrEqual(previousSidebarButton, of: context.window),
           (try? verifyStableContext(context, shouldContinue: shouldContinue)) != nil,
           shouldContinue() {
            AXUIElementPerformAction(previousSidebarButton, kAXPressAction as CFString)
        }
        if let previousFrontmost,
           previousFrontmost.processIdentifier != context.desktop.processIdentifier,
           shouldContinue() {
            previousFrontmost.activate(options: [.activateIgnoringOtherApps])
        }
    }

    private func hasExactHeader(title: String, in window: AXUIElement) -> Bool {
        guard let windowFrame = elementFrame(window) else { return false }
        let sidebarMaxX = windowFrame.minX + windowFrame.width * 0.26
        return findElements(window) { element in
            guard let frame = self.elementFrame(element),
                  frame.width > 0,
                  frame.height > 0,
                  frame.minX >= sidebarMaxX - 12,
                  frame.maxY <= windowFrame.minY + 110
            else {
                return false
            }
            return self.values(of: element).contains {
                Self.exactVisibleTitleMatch($0, title: title)
            }
        }.isEmpty == false
    }

    private func focusedWindow(_ root: AXUIElement) -> AXUIElement? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, kAXFocusedWindowAttribute as CFString, &raw) == .success,
              let raw,
              CFGetTypeID(raw) == AXUIElementGetTypeID()
        else {
            return nil
        }
        return unsafeBitCast(raw, to: AXUIElement.self)
    }

    private func focusedUIElement(_ root: AXUIElement) -> AXUIElement? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, kAXFocusedUIElementAttribute as CFString, &raw) == .success,
              let raw,
              CFGetTypeID(raw) == AXUIElementGetTypeID()
        else {
            return nil
        }
        return unsafeBitCast(raw, to: AXUIElement.self)
    }

    private func findElements(
        _ root: AXUIElement,
        role: String? = nil,
        maximumDepth: Int = 40,
        maximumCount: Int = 30_000,
        predicate: (AXUIElement) -> Bool
    ) -> [AXUIElement] {
        var visited = Set<CFHashCode>()
        var matches: [AXUIElement] = []
        func walk(_ element: AXUIElement, depth: Int) {
            guard depth <= maximumDepth, visited.count < maximumCount else { return }
            let identity = CFHash(element)
            guard visited.insert(identity).inserted else { return }
            if (role == nil || stringAttribute(element, kAXRoleAttribute) == role), predicate(element) {
                matches.append(element)
            }
            var rawChildren: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &rawChildren) == .success,
                  let children = rawChildren as? [AXUIElement]
            else {
                return
            }
            for child in children { walk(child, depth: depth + 1) }
        }
        walk(root, depth: 0)
        return matches
    }

    private func values(of element: AXUIElement) -> [String] {
        [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute]
            .compactMap { stringAttribute(element, $0) }
            .filter { !$0.isEmpty && !$0.contains("\n") && $0.count <= 512 }
    }

    private func stringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success else { return nil }
        if let value = raw as? String { return value }
        if let value = raw as? NSNumber { return value.stringValue }
        return nil
    }

    private func role(of element: AXUIElement) -> String? {
        stringAttribute(element, kAXRoleAttribute)
    }

    private func boolAttribute(_ element: AXUIElement, _ attribute: String) -> Bool? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success else { return nil }
        return (raw as? NSNumber)?.boolValue
    }

    private func elementFrame(_ element: AXUIElement) -> CGRect? {
        var rawPosition: CFTypeRef?
        var rawSize: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &rawPosition) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &rawSize) == .success,
              let rawPosition,
              let rawSize,
              CFGetTypeID(rawPosition) == AXValueGetTypeID(),
              CFGetTypeID(rawSize) == AXValueGetTypeID()
        else {
            return nil
        }
        let position = unsafeBitCast(rawPosition, to: AXValue.self)
        let size = unsafeBitCast(rawSize, to: AXValue.self)
        var point = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue(position, .cgPoint, &point),
              AXValueGetValue(size, .cgSize, &dimensions)
        else {
            return nil
        }
        return CGRect(origin: point, size: dimensions)
    }

    private func isDescendantOrEqual(_ candidate: AXUIElement, of ancestor: AXUIElement) -> Bool {
        if CFEqual(candidate, ancestor) { return true }
        return findElements(ancestor) { CFEqual($0, candidate) }.isEmpty == false
    }

    static func exactVisibleTitleMatch(_ value: String, title: String) -> Bool {
        let candidate = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let expected = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty, !expected.isEmpty else {
            return false
        }
        return candidate == expected
    }

    private static func matches(_ value: String, any prefixes: [String]) -> Bool {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return prefixes.contains { normalized.hasPrefix($0.lowercased()) }
    }

    static func choiceMatches(_ value: String, any choices: [String]) -> Bool {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return choices.contains { choice in
            let normalizedChoice = choice.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return normalized == normalizedChoice || normalized.hasPrefix(normalizedChoice + " ")
        }
    }

    private static func value(afterAny prefixes: [String], in value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.lowercased()
        guard let prefix = prefixes.first(where: { normalized.hasPrefix($0.lowercased()) }) else {
            return nil
        }
        return String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func modelOptionPrefixes(_ model: String) throws -> [String] {
        switch model {
        case "gpt-5.6-sol": return ["5.6 Sol", "GPT-5.6 Sol"]
        case "gpt-5.6-terra": return ["5.6 Terra", "GPT-5.6 Terra"]
        case "gpt-5.6-luna": return ["5.6 Luna", "GPT-5.6 Luna"]
        default: throw ThreadSettingsControllerError.commandFailed("unsupported model \(model)")
        }
    }

    private static func effortOptionPrefixes(_ effort: String) throws -> [String] {
        switch effort {
        case "medium": return ["中", "Medium"]
        case "high": return ["高", "High"]
        case "ultra": return ["极高", "Ultra"]
        case "max": return ["最高", "Max"]
        default: throw ThreadSettingsControllerError.commandFailed("unsupported effort \(effort)")
        }
    }

    private static let modelCategoryPrefixes = ["模型 ", "Model "]
    private static let effortCategoryPrefixes = ["推理强度 ", "Reasoning effort "]
    private static let speedCategoryPrefixes = ["速度 ", "Speed "]
    private static let standardOptionPrefixes = ["标准", "Standard", "Default"]
    private static let fastOptionPrefixes = ["快速", "Fast"]

    private static func desktopApplication() -> NSRunningApplication? {
        CodexDesktopResolver.controlledApplication()
    }

    private static func isAccessibilityTrusted(prompt: Bool) -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    private static func isValidThreadID(_ value: String) -> Bool {
        value.range(of: #"^[0-9a-fA-F-]{36}$"#, options: .regularExpression) != nil
    }
}

private struct ComposerSettingsSummary {
    let model: String
    let effort: String
    let speed: String
}

private extension Array {
    var only: Element? { count == 1 ? self[0] : nil }
}
