import Cocoa
@preconcurrency import EventKit
import CryptoKit
import CoreImage.CIFilterBuiltins

private struct SyncRecord: Codable {
    var sourceKey: String
    var calendarIdentifier: String
    var calendarTitle: String
    var title: String
    var startEpoch: TimeInterval
    var endEpoch: TimeInterval
    var isAllDay: Bool
    var fingerprint: String
    var feishuEventID: String
}

private final class EventSnapshot {
    let event: EKEvent
    let identity: AppleKey
    var sourceKey: String { identity.key }
    let payload: [String: Any]
    let fingerprint: String

    init(event: EKEvent, privateVisibility: Bool) {
        self.event = event
        let occurrence = event.occurrenceDate ?? event.startDate ?? Date()
        identity = AppleKey(calendar: event.calendar.calendarIdentifier, item: event.calendarItemIdentifier,
                            occurrence: occurrence, recurring: event.hasRecurrenceRules || event.isDetached)
        payload = EventSnapshot.makePayload(event: event, privateVisibility: privateVisibility)
        let data = try! JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        fingerprint = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func makePayload(event: EKEvent, privateVisibility: Bool) -> [String: Any] {
        let eventStart = event.startDate ?? Date()
        let eventEnd = event.endDate ?? eventStart
        var result: [String: Any] = [
            "summary": event.title?.isEmpty == false ? event.title! : "无标题日程",
            "free_busy_status": "busy",
            "visibility": privateVisibility ? "private" : "default",
            "attendee_ability": "none",
            "need_notification": false,
            "reminders": [],
            "vchat": ["vc_type": "no_meeting"]
        ]

        if event.isAllDay {
            let calendar = Calendar(identifier: .gregorian)
            let zone = event.timeZone ?? .current
            let endInclusive = calendar.date(byAdding: .day, value: -1, to: eventEnd) ?? eventStart
            result["start_time"] = ["date": dateOnly(eventStart, zone: zone), "timezone": "UTC"]
            result["end_time"] = ["date": dateOnly(max(endInclusive, eventStart), zone: zone), "timezone": "UTC"]
        } else {
            let zone = event.timeZone ?? .current
            result["start_time"] = FeishuEventTime.timestamp(eventStart, zone: zone)
            result["end_time"] = FeishuEventTime.timestamp(eventEnd, zone: zone)
        }

        if let notes = event.notes, !notes.isEmpty { result["description"] = notes }
        if let location = event.location, !location.isEmpty { result["location"] = ["name": location] }

        return result
    }

    private static func dateOnly(_ date: Date, zone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = zone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}

private enum SyncAction {
    case create, update, unchanged, delete, keepDeleted, ambiguous

    var label: String {
        switch self {
        case .create: return "新增"
        case .update: return "更新"
        case .unchanged: return "无变化"
        case .delete: return "删除"
        case .ambiguous: return "旧记录冲突，已跳过"
        case .keepDeleted: return "已删除（保留飞书）"
        }
    }
}

private struct PreviewItem {
    let action: SyncAction
    let snapshot: EventSnapshot?
    let record: SyncRecord?
    var incoming: RemoteEvent? = nil
    var removal: ImportRecord? = nil
}

private final class CalendarChoice {
    let calendar: EKCalendar
    let button: NSButton

    init(calendar: EKCalendar) {
        self.calendar = calendar
        button = NSButton(checkboxWithTitle: "\(calendar.source.title) — \(calendar.title)", target: nil, action: nil)
        button.state = (calendar.type == .birthday || calendar.type == .subscription) ? .off : .on
        button.toolTip = calendar.source.title
    }
}

private final class SyncViewController: NSViewController {
    private let cli = FeishuCLI()
    private var hasLoaded = false
    private var isBusy = false
    private var authorizationCancellation: CLICancellation?
    private var authorizationPanel: NSPanel?
    private var authorizationURL: URL?
    private var activeBatch: SyncBatch<PreviewItem>?
    private let connectionLabel = NSTextField(labelWithString: "正在检查连接…")
    private let connectionIcon = NSImageView()
    private let connectButton = NSButton(title: "连接飞书", target: nil, action: nil)
    private let selectAllButton = NSButton(title: "全选", target: nil, action: nil)
    private let selectNoneButton = NSButton(title: "全不选", target: nil, action: nil)
    private let eventStore = EKEventStore()
    private var choices: [CalendarChoice] = []
    private var previewItems: [PreviewItem] = []
    private var records: [String: SyncRecord] = [:]

    private var mirror = Mirror()
    private var mappingError: String?
    private var previewSourceID: String?
    private var previewOwner: String?
    private var access = false
    private let mode = NSSegmentedControl(labels: ["Apple → 飞书", "飞书 → Apple", "双向同步"], trackingMode: .selectOne, target: nil, action: nil)
    private var imports: Bool { mode.selectedSegment != 0 }
    private var exports: Bool { mode.selectedSegment != 1 }
    private let invitations = NSButton(checkboxWithTitle: "包含收到的飞书邀请", target: nil, action: nil)
    private let startPicker = NSDatePicker()
    private let endPicker = NSDatePicker()
    private let calendarStack = NSStackView()
    private let includeAllDay = NSButton(checkboxWithTitle: "包含全天日程", target: nil, action: nil)
    private let privateEvents = NSButton(checkboxWithTitle: "导出到飞书时设为私密", target: nil, action: nil)
    private let syncDeletions = NSButton(checkboxWithTitle: "同步删除（仅限已映射的副本）", target: nil, action: nil)
    private let previewText = NSTextView()
    private let statusLabel = NSTextField(labelWithString: "正在请求 Apple 日历访问权限…")
    private let previewButton = NSButton(title: "预览变化", target: nil, action: nil)
    private let syncButton = NSButton(title: "开始同步", target: nil, action: nil)

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 760, height: 730))
        let title = NSTextField(labelWithString: "Apple 日历与飞书")
        title.font = .systemFont(ofSize: 22, weight: .semibold)
        let subtitle = NSTextField(wrappingLabelWithString: "在原日历编辑日程。飞书日程将存入 Apple 日历中的独立日历。")
        subtitle.textColor = .secondaryLabelColor
        let titleStack = NSStackView(views: [title, subtitle])
        titleStack.orientation = .vertical
        titleStack.alignment = .leading
        titleStack.spacing = 3
        let appIcon = NSImageView(image: NSApp.applicationIconImage)
        appIcon.imageScaling = .scaleProportionallyUpOrDown
        appIcon.setAccessibilityElement(false)
        let header = NSStackView(views: [appIcon, titleStack])
        header.spacing = 10
        header.alignment = .centerY

        connectButton.target = self
        connectButton.action = #selector(connectFeishu)
        connectButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        let destinationLabel = NSTextField(labelWithString: "飞书主日历")
        destinationLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        connectionLabel.font = .systemFont(ofSize: 12)
        connectionLabel.textColor = .secondaryLabelColor
        connectionLabel.lineBreakMode = .byTruncatingTail
        connectionIcon.setAccessibilityElement(false)
        let connectionStatus = NSStackView(views: [connectionIcon, connectionLabel])
        connectionStatus.spacing = 5
        connectionStatus.alignment = .centerY
        let destination = NSStackView(views: [destinationLabel, connectionStatus])
        destination.orientation = .vertical
        destination.alignment = .leading
        destination.spacing = 3
        let connectionSpacer = NSView()
        connectionSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let connectionRow = NSStackView(views: [destination, connectionSpacer, connectButton])
        connectionRow.orientation = .horizontal
        connectionRow.spacing = 12
        connectionRow.alignment = .centerY
        connectionRow.edgeInsets = NSEdgeInsets(top: 5, left: 0, bottom: 5, right: 0)
        showConnectionStatus("正在检查连接…")
        let separator = NSBox()
        separator.boxType = .separator

        configure(startPicker)
        configure(endPicker)
        let today = Calendar.current.startOfDay(for: Date())
        startPicker.dateValue = today
        endPicker.dateValue = Calendar.current.date(byAdding: .month, value: 1, to: today) ?? today

        let dateRow = NSStackView(views: [
            NSTextField(labelWithString: "开始日期"), startPicker,
            NSTextField(labelWithString: "结束日期"), endPicker
        ])
        dateRow.orientation = .horizontal
        dateRow.spacing = 10
        dateRow.alignment = .centerY

        mode.selectedSegment = 2
        mode.target = self
        mode.action = #selector(invalidatePreview)
        let direction = NSStackView(views: [NSTextField(labelWithString: "同步方向"), mode])
        direction.spacing = 12
        let calendarHeader = NSTextField(labelWithString: "导出到飞书的 Apple 日历")
        calendarHeader.font = .systemFont(ofSize: 13, weight: .semibold)
        calendarStack.orientation = .vertical
        calendarStack.alignment = .leading
        calendarStack.spacing = 4
        calendarStack.edgeInsets = NSEdgeInsets(top: 7, left: 8, bottom: 7, right: 8)

        let calendarScroll = NSScrollView()
        calendarScroll.hasVerticalScroller = true
        calendarScroll.borderType = .bezelBorder
        calendarScroll.documentView = calendarStack
        calendarScroll.translatesAutoresizingMaskIntoConstraints = false
        calendarStack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            calendarStack.leadingAnchor.constraint(equalTo: calendarScroll.contentView.leadingAnchor),
            calendarStack.trailingAnchor.constraint(equalTo: calendarScroll.contentView.trailingAnchor),
            calendarStack.topAnchor.constraint(equalTo: calendarScroll.contentView.topAnchor),
            calendarStack.widthAnchor.constraint(equalTo: calendarScroll.contentView.widthAnchor)
        ])

        selectAllButton.target = self
        selectAllButton.action = #selector(selectAllCalendars)
        selectAllButton.bezelStyle = .inline
        selectNoneButton.target = self
        selectNoneButton.action = #selector(selectNoCalendars)
        selectNoneButton.bezelStyle = .inline
        let selectionRow = NSStackView(views: [selectAllButton, selectNoneButton])
        selectionRow.orientation = .horizontal
        selectionRow.spacing = 12

        privateEvents.state = .on
        includeAllDay.state = .off
        syncDeletions.state = .off
        for control in [includeAllDay, privateEvents, syncDeletions, invitations] {
            control.target = self
            control.action = #selector(invalidatePreview)
        }
        let optionRow = NSStackView(views: [privateEvents, invitations, includeAllDay])
        optionRow.spacing = 16
        let options = NSStackView(views: [optionRow, syncDeletions])
        options.orientation = .vertical
        options.alignment = .leading
        options.spacing = 5

        let previewHeader = NSTextField(labelWithString: "同步预览")
        previewHeader.font = .systemFont(ofSize: 13, weight: .semibold)
        previewText.isEditable = false
        previewText.isSelectable = true
        previewText.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        previewText.string = "选择日期和日历后，点击“预览变化”。"
        previewText.textContainerInset = NSSize(width: 8, height: 8)
        let previewScroll = NSScrollView()
        previewScroll.hasVerticalScroller = true
        previewScroll.borderType = .bezelBorder
        previewScroll.documentView = previewText
        previewScroll.translatesAutoresizingMaskIntoConstraints = false

        previewButton.target = self
        previewButton.action = #selector(buildPreview)
        previewButton.isEnabled = false
        syncButton.target = self
        syncButton.action = #selector(confirmSync)
        syncButton.isEnabled = false
        syncButton.keyEquivalent = "\r"

        let spacer = NSView()
        let bottom = NSStackView(views: [statusLabel, spacer, previewButton, syncButton])
        bottom.orientation = .horizontal
        bottom.alignment = .centerY
        bottom.spacing = 10
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let main = NSStackView(views: [header, connectionRow, separator, direction, dateRow, calendarHeader, calendarScroll, selectionRow, options, previewHeader, previewScroll, bottom])
        main.orientation = .vertical
        main.alignment = .leading
        main.spacing = 10
        main.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(main)
        NSLayoutConstraint.activate([
            main.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 22),
            main.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -22),
            main.topAnchor.constraint(equalTo: view.topAnchor, constant: 20),
            main.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -18),
            appIcon.widthAnchor.constraint(equalToConstant: 52),
            appIcon.heightAnchor.constraint(equalToConstant: 52),
            header.widthAnchor.constraint(equalTo: main.widthAnchor),
            connectionIcon.widthAnchor.constraint(equalToConstant: 12),
            connectionIcon.heightAnchor.constraint(equalToConstant: 12),
            connectionRow.widthAnchor.constraint(equalTo: main.widthAnchor),
            separator.widthAnchor.constraint(equalTo: main.widthAnchor),
            calendarScroll.widthAnchor.constraint(equalTo: main.widthAnchor),
            calendarScroll.heightAnchor.constraint(equalToConstant: 120),
            previewScroll.widthAnchor.constraint(equalTo: main.widthAnchor),
            previewScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 170),
            bottom.widthAnchor.constraint(equalTo: main.widthAnchor)
        ])
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard !hasLoaded else { return }
        hasLoaded = true
        loadRecords()
        requestCalendarAccess()
        checkConnection()
    }

    private func configure(_ picker: NSDatePicker) {
        picker.datePickerStyle = .textFieldAndStepper
        picker.datePickerElements = .yearMonthDay
        picker.locale = Locale(identifier: "zh_CN")
        picker.target = self
        picker.action = #selector(invalidatePreview)
    }

    private func requestCalendarAccess() {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: loadCalendars()
        case .notDetermined, .writeOnly:
            eventStore.requestFullAccessToEvents { [weak self] granted, error in
                DispatchQueue.main.async {
                    granted ? self?.loadCalendars() : self?.showCalendarAccessError(error)
                }
            }
        default: showCalendarAccessError(nil)
        }
    }

    private func loadCalendars() {
        access = true
        choices = eventStore.calendars(for: .event)
            .filter { $0.calendarIdentifier != mirror.calendarID }
            .sorted { ($0.source.title, $0.title) < ($1.source.title, $1.title) }
            .map(CalendarChoice.init)
        calendarStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        choices.forEach {
            $0.button.target = self
            $0.button.action = #selector(invalidatePreview)
            $0.button.isEnabled = !isBusy
            calendarStack.addArrangedSubview($0.button)
        }
        statusLabel.stringValue = "找到 \(choices.count) 个 Apple 日历"
        refreshControls()
    }

    private func showCalendarAccessError(_ error: Error?) {
        statusLabel.stringValue = "未获得 Apple 日历访问权限"
        showAlert("需要访问 Apple 日历", "请在“系统设置 → 隐私与安全性 → 日历”中允许本工具访问。" + (error.map { "\n\($0.localizedDescription)" } ?? ""))
    }

    @objc private func selectAllCalendars() { choices.forEach { $0.button.state = .on }; invalidatePreview() }
    @objc private func selectNoCalendars() { choices.forEach { $0.button.state = .off }; invalidatePreview() }

    @objc private func invalidatePreview() {
        guard !isBusy else { return }
        previewOwner = nil
        refreshControls()
        previewItems = []
        syncButton.isEnabled = false
        previewText.string = "设置已变化，请重新点击“预览变化”。"
    }

    private func refreshControls() {
        mode.isEnabled = !isBusy
        invitations.isEnabled = !isBusy && imports
        privateEvents.isEnabled = !isBusy && exports
        selectAllButton.isEnabled = !isBusy && exports
        selectNoneButton.isEnabled = !isBusy && exports
        choices.forEach { $0.button.isEnabled = !isBusy && exports }
        previewButton.isEnabled = !isBusy && access && (!exports || !choices.isEmpty)
    }

    private func setBusy(_ busy: Bool) {
        isBusy = busy
        for control: NSControl in [startPicker, endPicker, includeAllDay, privateEvents, syncDeletions, selectAllButton, selectNoneButton] {
            control.isEnabled = !busy
        }
        choices.forEach { $0.button.isEnabled = !busy }
        connectButton.isEnabled = !busy
        refreshControls()
        syncButton.isEnabled = !busy && previewItems.contains { [.create, .update, .delete].contains($0.action) }
    }

    private func checkConnection() {
        guard !isBusy else { return }
        setBusy(true)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let result = Result { try self.cli.identity() }
            DispatchQueue.main.async {
                self.setBusy(false)
                switch result {
                case .success(let identity): self.displayIdentity(identity)
                case .failure(let error):
                    self.showConnectionStatus("连接不可用")
                    self.connectionLabel.toolTip = error.localizedDescription
                }
            }
        }
    }

    private func displayIdentity(_ identity: FeishuIdentity) {
        showConnectionStatus(
            identity.isReady ? "已连接" + (identity.name.map { " · \($0)" } ?? "") : "未连接或授权已失效",
            connected: identity.isReady
        )
    }

    private func showConnectionStatus(_ text: String, connected: Bool = false) {
        connectionLabel.stringValue = text
        connectionLabel.toolTip = text
        connectionIcon.image = NSImage(
            systemSymbolName: connected ? "checkmark.circle.fill" : "circle",
            accessibilityDescription: nil
        )
        connectionIcon.contentTintColor = connected ? .systemGreen : .secondaryLabelColor
        connectButton.title = connected ? "重新授权" : "连接飞书"
    }

    @objc private func connectFeishu() {
        guard !isBusy else { return }
        beginAuthorization()
    }

    private func beginAuthorization() {
        let cancellation = CLICancellation()
        authorizationCancellation = cancellation
        setBusy(true)
        showConnectionStatus("正在获取授权链接…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                let authorization = try self.cli.beginAuthorization(cancellation: cancellation)
                DispatchQueue.main.async {
                    guard !cancellation.isCancelled else { return }
                    self.showAuthorization(authorization)
                }
                let identity = try self.cli.finishAuthorization(authorization, cancellation: cancellation)
                DispatchQueue.main.async { self.authorizationFinished(.success(identity)) }
            } catch {
                DispatchQueue.main.async { self.authorizationFinished(.failure(error)) }
            }
        }
    }

    private func showAuthorization(_ authorization: FeishuAuthorization) {
        authorizationURL = authorization.url
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 490), styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = "连接飞书"
        let title = NSTextField(labelWithString: "请用原来的飞书账号扫码授权")
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        let detail = NSTextField(wrappingLabelWithString: activeBatch == nil
            ? "完成授权后会自动检查连接，随后可继续预览和同步。"
            : "完成授权后会自动继续本次已确认的同步，已完成的日程不会重复处理。")
        let qr = NSImageView()
        qr.imageScaling = .scaleProportionallyUpOrDown
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(authorization.url.absoluteString.utf8)
        if let output = filter.outputImage,
           let image = CIContext().createCGImage(output.transformed(by: CGAffineTransform(scaleX: 8, y: 8)), from: output.extent.applying(CGAffineTransform(scaleX: 8, y: 8))) {
            qr.image = NSImage(cgImage: image, size: NSSize(width: 224, height: 224))
        }
        let link = NSTextField(wrappingLabelWithString: authorization.url.absoluteString)
        link.isSelectable = true
        link.font = .systemFont(ofSize: 11)
        link.textColor = .secondaryLabelColor
        let expiry = NSTextField(labelWithString: "授权链接约 \(max(1, Int(authorization.expiresIn / 60))) 分钟内有效；正在等待授权…")
        expiry.textColor = .secondaryLabelColor
        let open = NSButton(title: "打开授权页面", target: self, action: #selector(openAuthorizationPage))
        let cancel = NSButton(title: "取消授权", target: self, action: #selector(cancelAuthorization))
        let buttons = NSStackView(views: [open, cancel])
        buttons.spacing = 12
        let stack = NSStackView(views: [title, detail, qr, link, expiry, buttons])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView!.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: panel.contentView!.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: panel.contentView!.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: panel.contentView!.topAnchor, constant: 24),
            detail.widthAnchor.constraint(equalTo: stack.widthAnchor),
            link.widthAnchor.constraint(equalTo: stack.widthAnchor),
            qr.widthAnchor.constraint(equalToConstant: 224), qr.heightAnchor.constraint(equalToConstant: 224)
        ])
        authorizationPanel = panel
        showConnectionStatus("等待扫码或网页授权…")
        view.window?.beginSheet(panel)
        openAuthorizationPage()
    }

    @objc private func openAuthorizationPage() {
        if let authorizationURL { NSWorkspace.shared.open(authorizationURL) }
    }

    @objc private func cancelAuthorization() {
        guard let cancellation = authorizationCancellation else { return }
        cancellation.cancel()
        showConnectionStatus("正在取消授权…")
    }

    func stopRunningCommands() {
        authorizationCancellation?.cancel()
        cli.cancelRunningCommands()
    }

    private func authorizationFinished(_ result: Result<FeishuIdentity, Error>) {
        let outcome: Result<FeishuIdentity, Error> = authorizationCancellation?.isCancelled == true
            ? .failure(CLIError.cancelled) : result
        if let panel = authorizationPanel { view.window?.endSheet(panel); panel.orderOut(nil) }
        authorizationPanel = nil
        authorizationURL = nil
        authorizationCancellation = nil
        switch outcome {
        case .success(let identity):
            displayIdentity(identity)
            if let batch = activeBatch {
                do { try batch.acceptIdentity(identity) }
                catch {
                    stopBatch("飞书账号已变化", error.localizedDescription)
                    return
                }
                continueSync(batch)
            } else {
                setBusy(false)
            }
        case .failure(let error):
            showConnectionStatus("未完成授权")
            if activeBatch != nil {
                stopBatch("同步已暂停", error.localizedDescription + "\n已完成的日程已保存；重新连接后，请预览并确认剩余项目。")
            } else {
                setBusy(false)
                showAlert("未完成飞书授权", error.localizedDescription)
            }
            checkConnection()
        }
    }

    @objc private func buildPreview() {
        guard !isBusy else { return }
        if let error = mappingError { showAlert("无法读取同步记录", error); return }
        previewItems = []
        previewOwner = nil
        syncButton.isEnabled = false
        let selected = choices.filter { $0.button.state == .on && $0.calendar.calendarIdentifier != mirror.calendarID }.map(\.calendar)
        guard !exports || !selected.isEmpty else { showAlert("未选择日历", "请至少选择一个来源日历。"); return }
        let systemCalendar = Calendar.current
        let start = systemCalendar.startOfDay(for: startPicker.dateValue)
        let selectedEnd = systemCalendar.startOfDay(for: endPicker.dateValue)
        guard selectedEnd >= start, let end = systemCalendar.date(byAdding: .day, value: 1, to: selectedEnd) else {
            showAlert("日期范围无效", "结束日期不能早于开始日期。")
            return
        }

        guard end <= systemCalendar.date(byAdding: .year, value: 4, to: start)! else {
            showAlert("日期范围过长", "请分段预览，每次不超过四年。"); return
        }
        var items: [PreviewItem] = []
        if exports { items = exportPreview(start: start, end: end, selected: selected) }
        if imports {
            fetchImports(start: start, end: end, outgoing: items)
        } else {
            previewItems = items
            renderPreview()
        }
    }

    private func exportPreview(start: Date, end: Date, selected: [EKCalendar]) -> [PreviewItem] {
        let importedIDs = Set(mirror.events.values.map(\.localID))
        let predicate = eventStore.predicateForEvents(withStart: start, end: end, calendars: selected)
        let snapshots = eventStore.events(matching: predicate)
            .filter { $0.status != .canceled && $0.url?.scheme != "apple-feishu-sync" && !importedIDs.contains($0.calendarItemIdentifier) }
            .filter { includeAllDay.state == .on || !$0.isAllDay }
            .map { EventSnapshot(event: $0, privateVisibility: privateEvents.state == .on) }
            .sorted { ($0.event.startDate ?? .distantPast) < ($1.event.startDate ?? .distantPast) }

        var items: [PreviewItem] = []
        var liveKeys = Set<String>()
        let keys = Set(records.keys)
        for snapshot in snapshots {
            if let oldKey = snapshot.identity.match(in: keys), let record = records[oldKey] {
                liveKeys.insert(oldKey)
                items.append(PreviewItem(action: record.fingerprint == snapshot.fingerprint ? .unchanged : .update, snapshot: snapshot, record: record))
            } else if !snapshot.identity.recurring && snapshot.identity.legacyCandidates(in: keys).count > 1 {
                liveKeys.formUnion(snapshot.identity.legacyCandidates(in: keys))
                items.append(PreviewItem(action: .ambiguous, snapshot: snapshot, record: nil))
            } else {
                items.append(PreviewItem(action: .create, snapshot: snapshot, record: nil))
            }
        }

        let selectedIDs = Set(selected.map(\.calendarIdentifier))
        let missing = records.values.filter {
            selectedIDs.contains($0.calendarIdentifier) &&
            $0.startEpoch < end.timeIntervalSince1970 && $0.endEpoch > start.timeIntervalSince1970 &&
            (includeAllDay.state == .on || !$0.isAllDay) &&
            !liveKeys.contains($0.sourceKey) && !stillExists($0)
        }.sorted { $0.startEpoch < $1.startEpoch }
        items += missing.map { PreviewItem(action: syncDeletions.state == .on ? .delete : .keepDeleted, snapshot: nil, record: $0) }
        return items
    }

    private func stillExists(_ record: SyncRecord) -> Bool {
        let prefix = record.calendarIdentifier + "|"
        guard record.sourceKey.hasPrefix(prefix) else { return true }
        let raw = String(record.sourceKey.dropFirst(prefix.count))
        let identifier = raw.split(separator: "|").first.map(String.init) ?? raw
        guard let event = eventStore.calendarItem(withIdentifier: identifier) as? EKEvent else { return false }
        return !event.hasRecurrenceRules && !event.isDetached && event.status != .canceled
    }

    private func renderPreview(skipped: Int = 0) {
        let counts = Dictionary(grouping: previewItems, by: \.action.label).mapValues(\.count)
        var lines = ["新增 \(counts["新增", default: 0])　更新 \(counts["更新", default: 0])　无变化 \(counts["无变化", default: 0])　删除 \(counts["删除", default: 0])"]
        if imports {
            lines.append("飞书 → Apple  ·  " + destinationName + (skipped > 0 ? "  ·  已跳过 \(skipped) 项邀请或来源不明的日程" : ""))
        }
        lines.append(String(repeating: "─", count: 64))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        for item in previewItems {
            if let event = item.incoming {
                let time = event.allDay ? String(formatter.string(from: event.start).prefix(10)) + " 全天" : formatter.string(from: event.start) + " – " + formatter.string(from: event.end)
                lines.append("[飞书 → Apple · \(item.action.label)] \(time)　\(event.title)")
            } else if let old = item.removal {
                lines.append("[飞书 → Apple · 删除] \(formatter.string(from: old.start))　\(old.title)")
            } else if let snapshot = item.snapshot {
                let event = snapshot.event
                let time = event.isAllDay ? "全天" : "\(formatter.string(from: event.startDate ?? Date())) – \(formatter.string(from: event.endDate ?? event.startDate ?? Date()))"
                lines.append("[Apple → 飞书 · \(item.action.label)] \(time)　\(event.title ?? "无标题")　〈\(event.calendar.title)〉")
            } else if let record = item.record {
                lines.append("[Apple → 飞书 · \(item.action.label)] \(formatter.string(from: Date(timeIntervalSince1970: record.startEpoch)))　\(record.title)　〈\(record.calendarTitle)〉")
            }
        }
        if previewItems.isEmpty { lines.append("此范围内没有可同步的日程。") }
        previewText.string = lines.joined(separator: "\n")
        let actionable = previewItems.contains { [.create, .update, .delete].contains($0.action) }
        syncButton.isEnabled = actionable
        statusLabel.stringValue = "预览完成，共 \(previewItems.count) 项"
    }

    @objc private func confirmSync() {
        let createCount = previewItems.filter { $0.action == .create }.count
        let updateCount = previewItems.filter { $0.action == .update }.count
        let deleteCount = previewItems.filter { $0.action == .delete }.count
        let alert = NSAlert()
        alert.messageText = "确认同步预览中的变化？"
        alert.informativeText = "将新增 \(createCount) 项、更新 \(updateCount) 项、删除 \(deleteCount) 项。"
        if previewItems.contains(where: { $0.incoming != nil || $0.removal != nil }) {
            alert.informativeText += "\n写入位置：\(destinationName)。飞书日程以飞书端为准。"
        }
        alert.addButton(withTitle: "开始同步")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        runSync()
    }

    private func runSync() {
        let batch = SyncBatch(items: previewItems.filter { [.create, .update, .delete].contains($0.action) })
        guard !batch.items.isEmpty else { return }
        batch.expectedOpenID = previewOwner ?? mirror.owner
        activeBatch = batch
        setBusy(true)
        statusLabel.stringValue = "正在检查飞书授权…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                let identity = try self.cli.identity()
                if let expected = batch.expectedOpenID, let current = identity.openID, current != expected {
                    throw CLIError.failed("飞书账号已变化，请切回原账号并重新预览。")
                }
                if identity.isReady { try batch.acceptIdentity(identity) }
                else if batch.expectedOpenID == nil { batch.expectedOpenID = identity.openID }
                DispatchQueue.main.async {
                    self.displayIdentity(identity)
                    if identity.isReady { self.continueSync(batch) }
                    else { batch.attemptedAuthorization = true; self.beginAuthorization() }
                }
            } catch {
                DispatchQueue.main.async { self.stopBatch("无法连接飞书", error.localizedDescription) }
            }
        }
    }

    private func continueSync(_ batch: SyncBatch<PreviewItem>) {
        statusLabel.stringValue = "正在同步 \(batch.nextIndex) / \(batch.items.count)…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let finished = batch.run(perform: self.syncItem, title: {
                $0.incoming?.title ?? $0.removal?.title ?? $0.snapshot?.event.title ?? $0.record?.title ?? "未知日程"
            }, progress: { index in
                DispatchQueue.main.async { self.statusLabel.stringValue = "正在同步 \(index) / \(batch.items.count)…" }
            })
            DispatchQueue.main.async {
                if !finished {
                    self.showConnectionStatus("授权已失效")
                    if batch.attemptedAuthorization {
                        self.stopBatch("同步已暂停", "重新授权后仍无法操作日历。请检查飞书应用权限，再预览并确认剩余项目。")
                    } else {
                        batch.attemptedAuthorization = true
                        self.beginAuthorization()
                    }
                    return
                }
                self.activeBatch = nil
                self.setBusy(false)
                self.invalidatePreview()
                if self.imports { self.previewText.string = "同步已结束，点击“预览变化”重新核对。" }
                else { self.buildPreview() }
                self.statusLabel.stringValue = "同步完成：成功 \(batch.succeeded) 项，失败 \(batch.failures.count) 项"
                if batch.failures.isEmpty {
                    self.showAlert("同步完成", "已成功处理 \(batch.succeeded) 个日程。")
                } else {
                    self.showAlert("部分日程同步失败", batch.failures.prefix(8).joined(separator: "\n"))
                }
            }
        }
    }

    private func stopBatch(_ title: String, _ message: String) {
        activeBatch = nil
        setBusy(false)
        invalidatePreview()
        statusLabel.stringValue = title
        showAlert(title, message)
    }

    private func syncItem(_ item: PreviewItem) throws {
        if item.incoming != nil || item.removal != nil {
            try DispatchQueue.main.sync { try self.writeImport(item) }
            return
        }
        switch item.action {
        case .create:
            guard let snapshot = item.snapshot else { return }
            let response = try cli.call([
                "calendar", "events", "create", "--as", "user", "--calendar-id", "primary",
                "--idempotency-key", hash(snapshot.sourceKey), "--data", json(snapshot.payload), "--format", "json"
            ])
            guard let eventID = eventID(from: response) else { throw CLIError.failed("飞书未返回日程 ID") }
            records[snapshot.sourceKey] = record(for: snapshot, eventID: eventID)
        case .update:
            guard let snapshot = item.snapshot, let old = item.record else { return }
            _ = try cli.call([
                "calendar", "events", "patch", "--as", "user", "--calendar-id", "primary",
                "--event-id", old.feishuEventID, "--data", json(snapshot.payload), "--format", "json"
            ])
            records.removeValue(forKey: old.sourceKey)
            records[snapshot.sourceKey] = record(for: snapshot, eventID: old.feishuEventID)
        case .delete:
            guard let old = item.record else { return }
            _ = try cli.call([
                "calendar", "events", "delete", "--as", "user", "--calendar-id", "primary",
                "--event-id", old.feishuEventID, "--need-notification", "false", "--format", "json"
            ])
            records.removeValue(forKey: old.sourceKey)
        default: return
        }
        try saveRecords()
    }

    private func eventID(from response: [String: Any]) -> String? {
        let data = response["data"] as? [String: Any]
        let event = data?["event"] as? [String: Any]
        return event?["event_id"] as? String
    }

    private func record(for snapshot: EventSnapshot, eventID: String) -> SyncRecord {
        let event = snapshot.event
        return SyncRecord(sourceKey: snapshot.sourceKey, calendarIdentifier: event.calendar.calendarIdentifier,
                          calendarTitle: event.calendar.title, title: event.title ?? "无标题日程",
                          startEpoch: (event.startDate ?? Date()).timeIntervalSince1970, endEpoch: (event.endDate ?? event.startDate ?? Date()).timeIntervalSince1970,
                          isAllDay: event.isAllDay, fingerprint: snapshot.fingerprint, feishuEventID: eventID)
    }

    private func json(_ object: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(data: data, encoding: .utf8)!
    }

    private func hash(_ string: String) -> String {
        SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private var recordsURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("AppleToFeishuManualSync", isDirectory: true).appendingPathComponent("mappings.json")
    }

    private func loadRecords() {
        do {
            let decoder = JSONDecoder()
            if FileManager.default.fileExists(atPath: recordsURL.path) {
                let values = try decoder.decode([SyncRecord].self, from: Data(contentsOf: recordsURL))
                records = Dictionary(values.map { ($0.sourceKey, $0) }, uniquingKeysWith: { _, last in last })
            }
            if FileManager.default.fileExists(atPath: mirrorURL.path) {
                mirror = try decoder.decode(Mirror.self, from: Data(contentsOf: mirrorURL))
            }
        } catch { mappingError = error.localizedDescription }
    }

    private func saveRecords() throws {
        try FileManager.default.createDirectory(at: recordsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(Array(records.values))
        try data.write(to: recordsURL, options: .atomic)
    }

    private func showAlert(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}

private final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow!
    func applicationDidFinishLaunching(_ notification: Notification) {
        window = NSWindow(contentViewController: SyncViewController())
        window.title = "Apple 日历与飞书 · 手动同步"
        window.setContentSize(NSSize(width: 760, height: 730))
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) {
        (window.contentViewController as? SyncViewController)?.stopRunningCommands()
    }
}

@main
private enum AppleToFeishuApplication {
    static func main() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.regular)
        application.run()
        withExtendedLifetime(delegate) {}
    }
}

private extension SyncViewController {
    var mirrorURL: URL { recordsURL.deletingLastPathComponent().appendingPathComponent("imports.json") }

    func saveMirror() throws {
        try FileManager.default.createDirectory(at: mirrorURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(mirror).write(to: mirrorURL, options: .atomic)
    }

    var destination: EKCalendar? {
        mirror.calendarID.flatMap { eventStore.calendar(withIdentifier: $0) }
    }

    var destinationSource: EKSource? {
        eventStore.sources.first { $0.sourceType == .local } ??
        eventStore.sources.first { $0.sourceType == .calDAV && $0.title.lowercased() == "icloud" }
    }

    var destinationName: String {
        if let target = destination { return target.source.title + " / " + target.title }
        return (destinationSource?.title ?? "无可用账户") + " / 飞书（新建独立日历）"
    }

    func fetchImports(start: Date, end: Date, outgoing: [PreviewItem]) {
        if mirror.calendarID != nil && destination?.allowsContentModifications != true {
            showAlert("无法写入原来的飞书日历", "请检查该日历是否存在、已启用并允许写入。")
            return
        }
        guard destination != nil || destinationSource != nil else {
            showAlert("没有可用的目标日历", "请启用本机或 iCloud 日历。")
            return
        }
        previewSourceID = destination?.source.sourceIdentifier ?? destinationSource?.sourceIdentifier
        let exported = Set(records.values.map(\.feishuEventID))
        let invites = invitations.state == .on
        let days = includeAllDay.state == .on
        let deleting = syncDeletions.state == .on
        let check = mirror.events.values.filter {
            deleting && $0.start < end && $0.end > start && (days || !$0.allDay)
        }.map(\.id)
        let expected = mirror.owner
        setBusy(true)
        previewText.string = "正在读取飞书主日历…"
        statusLabel.stringValue = "正在预览…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                let identity = try self.cli.identity()
                guard identity.isReady, let owner = identity.openID, !owner.isEmpty else {
                    throw CLIError.failed("请先连接飞书或重新授权日历读取权限。")
                }
                guard expected == nil || expected == owner else { throw CLIError.failed("请切回原来同步的飞书账号。") }
                let remote = try RemoteView.read(start: start, end: end, owner: owner, exported: exported,
                                                 invitations: invites, allDay: days, check: check,
                                                 call: { try self.cli.call($0) })
                DispatchQueue.main.async {
                    self.displayIdentity(identity)
                    self.previewOwner = owner
                    self.previewItems = outgoing
                    for event in remote.events.values.sorted(by: { $0.start < $1.start }) {
                        let local = self.localEvent(id: event.id, owner: owner, near: event)
                        let action: SyncAction = local.map { self.matches($0, event) ? .unchanged : .update } ?? .create
                        self.previewItems.append(PreviewItem(action: action, snapshot: nil, record: nil, incoming: event))
                    }
                    for id in check where remote.cancelled.contains(id) {
                        guard let record = self.mirror.events[id], self.localEvent(id: id, owner: owner) != nil else { continue }
                        self.previewItems.append(PreviewItem(action: .delete, snapshot: nil, record: nil, removal: record))
                    }
                    self.setBusy(false)
                    self.renderPreview(skipped: remote.skipped)
                }
            } catch {
                DispatchQueue.main.async {
                    self.setBusy(false)
                    self.previewText.string = error.localizedDescription
                    self.statusLabel.stringValue = "飞书预览失败"
                    self.showAlert("无法读取飞书日程", error.localizedDescription + "\n请检查飞书日历读取权限，或切换到 Apple → 飞书。")
                }
            }
        }
    }

    func localEvent(id: String, owner: String, near event: RemoteEvent? = nil) -> EKEvent? {
        guard let target = destination else { return nil }
        let marker = RemoteEvent.marker(owner: owner, id: id)
        let old = mirror.events[id]
        if let old, let found = eventStore.calendarItem(withIdentifier: old.localID) as? EKEvent,
           found.calendar.calendarIdentifier == target.calendarIdentifier, found.url == marker || found.url == nil { return found }
        // Recover after a local identifier change or an interrupted mapping write.
        for date in Set([old?.start, event?.start].compactMap({ $0 })) {
            let query = eventStore.predicateForEvents(withStart: date.addingTimeInterval(-86400),
                                                     end: date.addingTimeInterval(86400), calendars: [target])
            if let found = eventStore.events(matching: query).first(where: { $0.url == marker }) { return found }
        }
        return nil
    }

    func matches(_ local: EKEvent, _ source: RemoteEvent) -> Bool {
        local.title == source.title && local.startDate == source.start && local.endDate == source.end &&
        local.isAllDay == source.allDay && (local.notes ?? "") == (source.notes ?? "") &&
        (local.location ?? "") == (source.location ?? "") &&
        (local.availability == .notSupported || (local.availability == .free) == source.free)
    }

    func writeImport(_ item: PreviewItem) throws {
        guard let owner = previewOwner, mirror.owner == nil || mirror.owner == owner else {
            throw CLIError.failed("飞书账号已变化，请重新预览。")
        }
        if mirror.calendarID == nil {
            guard let source = destinationSource, source.sourceIdentifier == previewSourceID else { throw CLIError.failed("未找到本机或 iCloud 日历。") }
            let calendar = EKCalendar(for: .event, eventStore: eventStore)
            calendar.source = source
            calendar.title = "飞书"
            try eventStore.saveCalendar(calendar, commit: true)
            mirror.calendarID = calendar.calendarIdentifier
            mirror.owner = owner
        }
        guard let target = destination, target.allowsContentModifications else { throw CLIError.failed("飞书副本日历不可写。") }
        try saveMirror()
        if let old = item.removal {
            guard let local = localEvent(id: old.id, owner: owner), local.calendarItemIdentifier == old.localID,
                  local.url == RemoteEvent.marker(owner: owner, id: old.id),
                  !local.hasRecurrenceRules else { throw CLIError.failed("本地日程已变化，请重新预览。") }
            try eventStore.remove(local, span: .thisEvent, commit: true)
            mirror.events.removeValue(forKey: old.id)
        } else if let event = item.incoming {
            let existing = localEvent(id: event.id, owner: owner, near: event)
            guard (existing == nil) == (item.action == .create), existing?.hasRecurrenceRules != true else {
                throw CLIError.failed("本地日程已变化，请重新预览。")
            }
            let local = existing ?? EKEvent(eventStore: eventStore)
            local.calendar = target
            local.title = event.title
            local.isAllDay = event.allDay
            local.timeZone = event.zone
            local.startDate = event.start
            local.endDate = event.end
            local.notes = event.notes
            local.location = event.location
            local.url = RemoteEvent.marker(owner: owner, id: event.id)
            if target.supportedEventAvailabilities.contains(event.free ? .free : .busy) {
                local.availability = event.free ? .free : .busy
            }
            try eventStore.save(local, span: .thisEvent, commit: true)
            mirror.events[event.id] = ImportRecord(id: event.id, localID: local.calendarItemIdentifier,
                                                   start: event.start, end: event.end, allDay: event.allDay, title: event.title)
        }
        try saveMirror()
    }
}
