import AppKit
import Combine
import Foundation
import SwiftUI

// MARK: - Ticket (thread-safe progress for one operation)

enum TransferKind: Sendable {
    case copy, move, extract, compress

    var symbol: String {
        switch self {
        case .copy: "doc.on.doc"
        case .move: "arrow.right.doc.on.clipboard"
        case .extract: "archivebox"
        case .compress: "doc.zipper"
        }
    }
}

/// Progress for one running file operation. Background work writes to it;
/// `TransferCenter` reads it on the main actor a few times a second.
final class TransferTicket: @unchecked Sendable {
    @TaskLocal static var current: TransferTicket?

    let id = UUID()
    let kind: TransferKind
    let title: String
    let started = Date()

    private let lock = NSLock()
    private let outputLock = NSLock()
    private var _total: Int64 = 0
    private var _done: Int64 = 0
    private var _item = ""
    private var _phase: String?
    private var _cancelled = false
    private var cancelHandler: (@Sendable () -> Void)?
    private var outputHandler: (@Sendable (String) -> Void)?
    private var linked: Progress?

    init(kind: TransferKind, title: String) {
        self.kind = kind
        self.title = title
    }

    struct Snapshot {
        var total: Int64
        var done: Int64
        var item: String
        var phase: String?
        var cancelled: Bool
    }

    var snapshot: Snapshot {
        lock.withLock { Snapshot(total: _total, done: _done, item: _item, phase: _phase, cancelled: _cancelled) }
    }

    var isCancelled: Bool { lock.withLock { _cancelled } }
    var total: Int64 { lock.withLock { _total } }
    var done: Int64 { lock.withLock { _done } }

    func setTotal(_ value: Int64) {
        lock.withLock { _total = max(0, value) }
        syncLinked()
    }

    func setDone(_ value: Int64) {
        lock.withLock {
            let clamped = max(0, value)
            _done = _total > 0 ? min(clamped, _total) : clamped
        }
        syncLinked()
    }

    func add(_ bytes: Int64) {
        setDone(done + bytes)
    }

    func setItem(_ name: String) {
        lock.withLock { _item = name }
    }

    func setPhase(_ phase: String?) {
        lock.withLock { _phase = phase }
    }

    /// Restart the counters for a second phase of the same job.
    func reset(total: Int64, phase: String?) {
        lock.withLock {
            _total = max(0, total)
            _done = 0
            _phase = phase
            _item = ""
        }
        syncLinked()
    }

    func finishCounters() {
        lock.withLock { if _total > 0 { _done = _total } }
        syncLinked()
    }

    func cancel() {
        let handler: (@Sendable () -> Void)? = lock.withLock {
            guard !_cancelled else { return nil }
            _cancelled = true
            return cancelHandler
        }
        handler?()
        linked?.cancel()
    }

    func checkCancelled() throws {
        if isCancelled { throw MacManagerError.cancelled }
    }

    /// Run `handler` if the user cancels while it is set. Pass nil to clear.
    func setCancelHandler(_ handler: (@Sendable () -> Void)?) {
        let runNow: Bool = lock.withLock {
            cancelHandler = handler
            return _cancelled && handler != nil
        }
        if runNow { handler?() }
    }

    /// Text a child process prints while this ticket is current.
    func setOutputHandler(_ handler: (@Sendable (String) -> Void)?) {
        outputLock.withLock { outputHandler = handler }
    }

    func receiveOutput(_ data: Data) {
        outputLock.withLock {
            guard let outputHandler else { return }
            outputHandler(String(decoding: data, as: UTF8.self))
        }
    }

    /// Mirror progress into a Foundation `Progress` (shown by Finder for drags).
    func link(_ progress: Progress) {
        lock.withLock { linked = progress }
        syncLinked()
    }

    private func syncLinked() {
        let (progress, total, done) = lock.withLock { (linked, _total, _done) }
        guard let progress else { return }
        if total > 0 {
            progress.totalUnitCount = 1000
            progress.completedUnitCount = Int64(Double(done) / Double(total) * 1000)
        }
    }
}

// MARK: - Center (what the UI shows)

struct TransferRow: Identifiable, Equatable {
    var id: UUID
    var kind: TransferKind
    var title: String
    var item: String
    var phase: String?
    var total: Int64
    var done: Int64
    var bytesPerSecond: Double
    var cancelled: Bool

    var fraction: Double? {
        guard total > 0 else { return nil }
        return min(1, Double(done) / Double(total))
    }

    var detail: String {
        let fmt = ByteCountFormatter()
        fmt.countStyle = .file
        var parts: [String] = []
        if total > 0 {
            parts.append("\(fmt.string(fromByteCount: done)) of \(fmt.string(fromByteCount: total))")
        } else if done > 0 {
            parts.append(fmt.string(fromByteCount: done))
        }
        if bytesPerSecond > 1 {
            parts.append("\(fmt.string(fromByteCount: Int64(bytesPerSecond)))/s")
            if total > done {
                let seconds = Double(total - done) / bytesPerSecond
                parts.append(Self.remaining(seconds))
            }
        }
        if cancelled { parts.append("Cancelling…") }
        return parts.joined(separator: " · ")
    }

    private static func remaining(_ seconds: Double) -> String {
        if seconds < 5 { return "a few seconds left" }
        if seconds < 60 { return "\(Int(seconds)) s left" }
        if seconds < 3600 { return "about \(Int(seconds / 60) + 1) min left" }
        let hours = Int(seconds / 3600)
        let minutes = Int(seconds.truncatingRemainder(dividingBy: 3600) / 60)
        return "about \(hours) h \(minutes) min left"
    }
}

@MainActor
final class TransferCenter: ObservableObject {
    static let shared = TransferCenter()

    @Published private(set) var rows: [TransferRow] = []

    private var tickets: [TransferTicket] = []
    private var speed: [UUID: (done: Int64, time: Date, rate: Double)] = [:]
    private var timer: Timer?

    /// Operations shorter than this never show a panel (avoids flicker).
    private let showAfter: TimeInterval = 0.35

    var overallFraction: Double? {
        let measurable = rows.filter { $0.total > 0 }
        guard !measurable.isEmpty else { return nil }
        let total = measurable.reduce(Int64(0)) { $0 + $1.total }
        let done = measurable.reduce(Int64(0)) { $0 + $1.done }
        return total > 0 ? Double(done) / Double(total) : nil
    }

    func begin(_ kind: TransferKind, title: String) -> TransferTicket {
        let ticket = TransferTicket(kind: kind, title: title)
        track(ticket)
        return ticket
    }

    func track(_ ticket: TransferTicket) {
        tickets.append(ticket)
        speed[ticket.id] = (0, Date(), 0)
        startTimer()
    }

    nonisolated static func trackFromBackground(_ ticket: TransferTicket) {
        Task { @MainActor in TransferCenter.shared.track(ticket) }
    }

    nonisolated static func endFromBackground(_ ticket: TransferTicket) {
        Task { @MainActor in TransferCenter.shared.end(ticket) }
    }

    func end(_ ticket: TransferTicket) {
        tickets.removeAll { $0.id == ticket.id }
        speed[ticket.id] = nil
        refresh()
        if tickets.isEmpty {
            timer?.invalidate()
            timer = nil
        }
    }

    func cancel(_ id: UUID) {
        tickets.first { $0.id == id }?.cancel()
        refresh()
    }

    func cancelAll() {
        tickets.forEach { $0.cancel() }
        refresh()
    }

    private func startTimer() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.2, repeats: true) { _ in
            Task { @MainActor in TransferCenter.shared.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func refresh() {
        let now = Date()
        var next: [TransferRow] = []
        for ticket in tickets where now.timeIntervalSince(ticket.started) >= showAfter {
            let snap = ticket.snapshot
            var rate = 0.0
            if let last = speed[ticket.id] {
                let dt = now.timeIntervalSince(last.time)
                if dt >= 0.5 {
                    let instant = Double(max(0, snap.done - last.done)) / dt
                    rate = last.rate == 0 ? instant : last.rate * 0.7 + instant * 0.3
                    speed[ticket.id] = (snap.done, now, rate)
                } else {
                    rate = last.rate
                }
            }
            next.append(
                TransferRow(
                    id: ticket.id,
                    kind: ticket.kind,
                    title: ticket.title,
                    item: snap.item,
                    phase: snap.phase,
                    total: snap.total,
                    done: snap.done,
                    bytesPerSecond: rate,
                    cancelled: snap.cancelled
                )
            )
        }
        if next != rows { rows = next }
        updateDock()
    }

    private func updateDock() {
        let tile = NSApp.dockTile
        if let fraction = overallFraction, !rows.isEmpty {
            let view = tile.contentView as? DockProgressView ?? DockProgressView()
            view.fraction = fraction
            tile.contentView = view
        } else if tile.contentView != nil {
            tile.contentView = nil
        }
        tile.display()
    }
}

/// App icon with a progress bar along the bottom, shown in the Dock.
private final class DockProgressView: NSView {
    var fraction: Double = 0

    override func draw(_ dirtyRect: NSRect) {
        NSApp.applicationIconImage?.draw(in: bounds)
        let height = bounds.height * 0.11
        let inset = bounds.width * 0.1
        let track = NSRect(x: inset, y: bounds.height * 0.08, width: bounds.width - inset * 2, height: height)
        let radius = height / 2
        NSColor.black.withAlphaComponent(0.55).setFill()
        NSBezierPath(roundedRect: track, xRadius: radius, yRadius: radius).fill()
        var fill = track.insetBy(dx: 2, dy: 2)
        fill.size.width = max(fill.height, fill.width * CGFloat(min(1, max(0, fraction))))
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: fill, xRadius: fill.height / 2, yRadius: fill.height / 2).fill()
    }
}

// MARK: - File copy with byte progress

enum FileCopier {
    /// Total bytes of regular files under the given items (links are not followed).
    static func totalSize(of urls: [URL]) -> Int64 {
        urls.reduce(Int64(0)) { $0 + size(of: $1) }
    }

    static func size(of url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return 0 }
        if values.isSymbolicLink == true { return 0 }
        if values.isDirectory != true { return Int64(values.fileSize ?? 0) }
        var total: Int64 = 0
        let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys), options: [])
        while let child = enumerator?.nextObject() as? URL {
            guard let v = try? child.resourceValues(forKeys: keys), v.isRegularFile == true else { continue }
            total += Int64(v.fileSize ?? 0)
        }
        return total
    }

    static func sameVolume(_ a: URL, _ b: URL) -> Bool {
        let ka = try? a.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
        let kb = try? b.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
        guard let ka, let kb else { return false }
        return ka.isEqual(kb)
    }

    private final class Context {
        let ticket: TransferTicket
        let start: Int64
        var finished: Int64 = 0
        init(ticket: TransferTicket) {
            self.ticket = ticket
            start = ticket.done
        }
    }

    /// Copy a file or folder like `FileManager.copyItem`, reporting bytes to `ticket`.
    /// APFS clones are used when possible, so same-disk copies stay instant.
    static func copy(_ source: URL, to destination: URL, ticket: TransferTicket?) throws {
        guard let ticket else {
            try FileManager.default.copyItem(at: source, to: destination)
            return
        }
        try ticket.checkCancelled()
        ticket.setItem(source.lastPathComponent)
        let expected = size(of: source)
        let context = Context(ticket: ticket)

        let callback: copyfile_callback_t = { what, stage, state, src, _, ctx in
            guard let ctx else { return COPYFILE_CONTINUE }
            let box = Unmanaged<Context>.fromOpaque(ctx).takeUnretainedValue()
            if box.ticket.isCancelled { return COPYFILE_QUIT }
            if stage == COPYFILE_ERR { return COPYFILE_QUIT }
            switch what {
            case COPYFILE_RECURSE_FILE:
                if stage == COPYFILE_START, let src {
                    box.ticket.setItem(URL(fileURLWithPath: String(cString: src)).lastPathComponent)
                } else if stage == COPYFILE_FINISH, let src {
                    var info = stat()
                    if lstat(src, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG {
                        box.finished += Int64(info.st_size)
                    }
                    box.ticket.setDone(box.start + box.finished)
                }
            case COPYFILE_COPY_DATA:
                if stage == COPYFILE_PROGRESS, let state {
                    var copied: off_t = 0
                    if copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied) == 0 {
                        box.ticket.setDone(box.start + box.finished + Int64(copied))
                    }
                }
            default:
                break
            }
            return COPYFILE_CONTINUE
        }

        let state = copyfile_state_alloc()
        defer { copyfile_state_free(state) }
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self))
        let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_NOFOLLOW | COPYFILE_CLONE | COPYFILE_EXCL)
        let result: Int32 = withExtendedLifetime(context) {
            copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(context).toOpaque())
            return copyfile(source.path, destination.path, state, flags)
        }
        let code = errno
        if result != 0 {
            if ticket.isCancelled {
                try? FileManager.default.removeItem(at: destination)
                throw MacManagerError.cancelled
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [
                NSLocalizedDescriptionKey: "Could not copy “\(source.lastPathComponent)”: \(String(cString: strerror(code)))"
            ])
        }
        ticket.setDone(context.start + expected)
    }

    /// Move like `FileManager.moveItem`. Across disks it copies with progress, then removes the original.
    static func move(_ source: URL, to destination: URL, ticket: TransferTicket?) throws {
        if sameVolume(source, destination.deletingLastPathComponent()) || ticket == nil {
            try FileManager.default.moveItem(at: source, to: destination)
            return
        }
        try copy(source, to: destination, ticket: ticket)
        try FileManager.default.removeItem(at: source)
    }

    static func uniqueURL(in folder: URL, name: String) -> URL {
        var dest = folder.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: dest.path) { return dest }
        let base = URL(fileURLWithPath: name).deletingPathExtension().lastPathComponent
        let ext = URL(fileURLWithPath: name).pathExtension
        var index = 2
        repeat {
            let next = ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)"
            dest = folder.appendingPathComponent(next)
            index += 1
        } while FileManager.default.fileExists(atPath: dest.path)
        return dest
    }
}

// MARK: - Extraction progress (watches the files appear)

/// Extract tools do not report progress, so this watches the destination grow
/// and compares it with the archive's listed uncompressed sizes.
final class ExtractionMonitor: @unchecked Sendable {
    private let destination: URL
    private let expectedRoots: Set<String>
    private let initialItems: Set<String>
    private let baseline: Int64
    private let ticket: TransferTicket
    private let queue = DispatchQueue(label: "macmanager.extract-monitor", qos: .utility)
    private var timer: DispatchSourceTimer?

    init(destination: URL, expectedRoots: Set<String>, ticket: TransferTicket) {
        self.destination = destination
        self.expectedRoots = expectedRoots
        self.ticket = ticket
        let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: destination.path)) ?? [])
        initialItems = existing
        baseline = expectedRoots
            .filter { existing.contains($0) }
            .reduce(Int64(0)) { $0 + FileCopier.size(of: destination.appendingPathComponent($1)) }
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.4)
        timer.setEventHandler { [weak self] in self?.poll() }
        timer.resume()
        self.timer = timer
    }

    func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
        }
    }

    private func poll() {
        let current = Set((try? FileManager.default.contentsOfDirectory(atPath: destination.path)) ?? [])
        let watched = expectedRoots.union(current.subtracting(initialItems)).intersection(current)
        let size = watched.reduce(Int64(0)) { $0 + FileCopier.size(of: destination.appendingPathComponent($1)) }
        ticket.setDone(max(0, size - baseline))
    }
}

extension ArchiveEngine {
    /// Bytes the given selection will write when extracted (directories expanded).
    static func expectedSize(of selection: [ArchiveEntry]?, in all: [ArchiveEntry]) -> Int64 {
        let files: [ArchiveEntry]
        if let selection, !selection.isEmpty {
            var seen = Set<String>()
            files = selection.flatMap { root -> [ArchiveEntry] in
                if root.isDirectory {
                    return all.filter { !$0.isDirectory && $0.path.hasPrefix(root.path + "/") }
                }
                return [root]
            }.filter { seen.insert($0.path).inserted }
        } else {
            files = all.filter { !$0.isDirectory }
        }
        return files.reduce(Int64(0)) { $0 + max(0, $1.uncompressedSize) }
    }

    /// `extract` with byte progress reported to `ticket`.
    static func extract(
        url: URL,
        format: ArchiveFormat,
        destination: URL,
        entries: [ArchiveEntry]?,
        allEntries: [ArchiveEntry],
        password: String?,
        ticket: TransferTicket
    ) throws {
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        ticket.setTotal(expectedSize(of: entries, in: allEntries))
        let source = entries ?? allEntries
        let roots = Set(source.compactMap { $0.path.split(separator: "/").first.map(String.init) })
        let monitor = ExtractionMonitor(destination: destination, expectedRoots: roots, ticket: ticket)
        monitor.start()
        defer { monitor.stop() }
        try TransferTicket.$current.withValue(ticket) {
            try extract(url: url, format: format, destination: destination, entries: entries, password: password)
        }
        try ticket.checkCancelled()
        ticket.finishCounters()
    }
}

// MARK: - Panel

struct TransferPanel: View {
    @ObservedObject var center = TransferCenter.shared

    var body: some View {
        if !center.rows.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(center.rows) { row in
                    TransferRowView(row: row) { center.cancel(row.id) }
                    if row.id != center.rows.last?.id {
                        Divider()
                    }
                }
            }
            .padding(12)
            .frame(width: 340)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(.separator, lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
            .padding(14)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

private struct TransferRowView: View {
    var row: TransferRow
    var onCancel: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: row.kind.symbol)
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(row.title)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    if let fraction = row.fraction {
                        Text(fraction, format: .percent.precision(.fractionLength(0)))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                if let fraction = row.fraction {
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                }
                let sub = [row.phase, row.item.isEmpty ? nil : row.item].compactMap { $0 }.joined(separator: " — ")
                if !sub.isEmpty {
                    Text(sub)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if !row.detail.isEmpty {
                    Text(row.detail)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Stop")
            .disabled(row.cancelled)
        }
    }
}
