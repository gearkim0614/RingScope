import Foundation

// The foreground database stays under complete protection. Each confirmed
// background page is written once. After close, reading it requires unlock.
struct HistoryInbox {
    struct Batch: Codable {
        let id: Data
        let start: UInt32
        let last: UInt32
        let records: [SensorRecord]
        let received: Date
        var battery: Int?
    }

    let id: Data
    let folder: URL

    init(id: Data, directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]) {
        self.id = id
        let name = id.map { String(format: "%02x", $0) }.joined()
        folder = directory.appendingPathComponent("RingInbox", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
    }

    // Prepare the directory in the foreground, while protected data is available.
    func prepare() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        #if os(iOS)
        try fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                             ofItemAtPath: folder.path)
        #endif
        var directory = folder
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try directory.setResourceValues(flags)
    }

    @discardableResult
    func enqueue(_ page: HistoryPage, battery: Int? = nil) throws -> URL? {
        guard page.complete else { throw RingArchive.Failure.incomplete }
        guard let last = page.lastTick, last >= page.start else { return nil }
        let packet = Batch(id: id, start: page.start, last: last, records: page.records, received: Date(), battery: battery)
        let name = String(format: "%010u-", last) + UUID().uuidString + ".batch"
        let url = folder.appendingPathComponent(name)
        let bytes = try PropertyListEncoder().encode(packet)
        #if os(iOS)
        try bytes.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
        #else
        try bytes.write(to: url, options: .atomic)
        #endif
        return url
    }

    func merge(into archive: RingArchive) throws -> (pages: Int, records: Int) {
        guard id == archive.id else { throw RingArchive.Failure.incomplete }
        let fm = FileManager.default
        guard fm.fileExists(atPath: folder.path) else { return (0,0) }
        let pending = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "batch" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        var count = 0
        for file in pending {
            let batch = try PropertyListDecoder().decode(Batch.self, from: Data(contentsOf: file))
            guard batch.id == archive.id, batch.last >= batch.start, batch.records.count <= HistoryPage.size,
                  batch.records.allSatisfy({ (batch.start...batch.last).contains($0.ringTicks) }) else {
                throw RingArchive.Failure.incomplete
            }
            // Commit first. A crash before unlinking replays the exact same packet IDs.
            count += try archive.saveBatch(batch).count
            try fm.removeItem(at: file)
        }
        return (pending.count, count)
    }
}

struct PulseGap: Identifiable {
    let start: UInt32
    let end: UInt32
    let rejected: Int
    let unsupported: Int
    let other: Int
    let motion: Int
    let ongoing: Bool
    var id: UInt32 { start }
    var seconds: Int { (Int(end - start) + 5)/10 }
    var duration: String { "\(seconds / 60)m \(seconds % 60)s" }
    var explanation: String {
        let detail: String
        if unsupported > 0 {
            detail = "Some beat records could not be decoded."
        } else if rejected > 0 {
            detail = rejected == 1 ? "One pulse packet had no usable beats." : "\(rejected) pulse packets had no usable beats."
        } else { detail = "No pulse packets arrived." }
        if other == 1 { return detail + " The ring recorded one other event." }
        return detail + (other > 0 ? " The ring recorded \(other) other events." : " No other records in this interval.")
    }
}

struct Coverage {
    let motion: Int
    let gaitParts: Int
    let temperatures: Int
    let heartPackets: Int
    let usableHeartPackets: Int
    let validBeats: Int
    let records: Int
    let longestPulseGap: Int?
    let occupiedMinutes: Int
    let gaps: [PulseGap]
    let lastPulse: UInt32?

    init(records: [SensorRecord], endTick: UInt32? = nil) {
        self.records = records.count
        motion = records.filter { $0.type == 0x47 }.count
        gaitParts = records.filter { [0x7e,0x7f].contains($0.type) }.count
        temperatures = records.filter { [0x46,0x69,0x75].contains($0.type) }.count
        let packets = records.filter { [0x60,0x80,0x5d,0x6a].contains($0.type) }
        heartPackets = packets.count
        let accepted = packets.filter { !$0.heartRates.isEmpty }
        usableHeartPackets = accepted.count
        validBeats = accepted.reduce(0) { $0 + $1.heartRates.count }
        let times = accepted.map(\.ringTicks).sorted()
        lastPulse = times.last
        longestPulseGap = zip(times,times.dropFirst()).map { (Int($1-$0)+5)/10 }.max()
        // Count evidence strictly between good packets. Never extrapolate
        // beyond the latest recorded event when the ring is disconnected.
        let latest = records.map(\.ringTicks).max() ?? 0
        let anchor = endTick ?? latest
        occupiedMinutes = Set(records.compactMap { event -> UInt32? in
            guard event.ringTicks <= anchor else { return nil }
            let age = anchor - event.ringTicks
            return age < 36000 ? age/600 : nil
        }).count
        var intervals = [PulseGap]()
        for (index, start) in times.enumerated() {
            let open = index == times.count - 1
            let end = open ? latest : times[index + 1]
            guard end - start >= 1200 else { continue }
            let inside = records.filter { $0.ringTicks > start && ($0.ringTicks < end || (open && $0.ringTicks == end)) }
            let rejected = inside.filter { [0x60,0x80,0x5d,0x6a].contains($0.type) }.count
            let unsupported = inside.filter { [0x44,0x71].contains($0.type) }.count
            intervals.append(PulseGap(start: start, end: end, rejected: rejected, unsupported: unsupported,
                                      other: inside.count - rejected - unsupported,
                                      motion: inside.filter { $0.type == 0x47 }.count, ongoing: open))
        }
        gaps = intervals.reversed()
    }
}
