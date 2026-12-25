import Contacts
import CoreLocation
import EventKit
import Foundation
#if os(iOS)
import HealthKit
#endif

// Lecture réelle des données de l'appareil, uniquement à la demande (outil d'un agent ou bouton
// « Test ») et uniquement pour un connecteur activé. Rien n'est gardé ni journalisé : le résultat
// part au daemon, qui le rend à l'agent.

public enum ConnectorAvailability: Equatable, Sendable {
    case available
    case unavailable(String)
    case comingSoon(String)
}

public enum ConnectorAuthorization: Sendable {
    case notDetermined, denied, authorized
}

public struct DeviceConnectorError: LocalizedError, Sendable {
    public let message: String
    public init(_ m: String) { message = m }
    public var errorDescription: String? { message }
}

/// Entitlements signés dans l'app (HealthKit, FinanceKit demandent un profil Apple).
public enum AppEntitlements {
    public static func has(_ key: String) -> Bool {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let v = SecTaskCopyValueForEntitlement(task, key as CFString, nil)
        if let b = v as? Bool { return b }
        return v != nil
        #else
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else { return false }
        let text = String(decoding: data, as: UTF8.self)
        guard let start = text.range(of: "<?xml"), let end = text.range(of: "</plist>") else { return false }
        let xml = Data(text[start.lowerBound..<end.upperBound].utf8)
        guard let plist = try? PropertyListSerialization.propertyList(from: xml, format: nil) as? [String: Any],
              let ents = plist["Entitlements"] as? [String: Any], let v = ents[key] else { return false }
        if let b = v as? Bool { return b }
        return true
        #endif
    }
}

@MainActor
public class DeviceConnectorProviders {
    var onAuthorizationChange: (() -> Void)?
    /// Made at its first use: a connector that is off needs none.
    private lazy var events = newEvents()
    private lazy var location: LocationReader = {
        let r = LocationReader()
        r.onChange = { [weak self] in self?.onAuthorizationChange?() }
        return r
    }()
    #if os(iOS)
    private let health = HKHealthStore()
    #endif

    init() {}

    func newEvents() -> EKEventStore { EKEventStore() }

    // MARK: Disponibilité

    public func availability(_ kind: DeviceConnectorKind) -> ConnectorAvailability {
        switch kind {
        case .calendar, .reminders, .contacts, .location, .passwords:
            return .available
        case .email:
            // Served by the daemon through Fondation Computer Helper (AppleMailConnector).
            return .available
        case .health:
            #if os(iOS)
            guard HKHealthStore.isHealthDataAvailable() else {
                return .unavailable("Health data is not available on this device.")
            }
            guard AppEntitlements.has("com.apple.developer.healthkit") else {
                return .unavailable("This build of Fondation is not signed with the HealthKit capability. It needs a build signed with an Apple Developer account that has HealthKit enabled.")
            }
            return .available
            #else
            return .unavailable("Health data lives on the iPhone. Connect Health from Fondation on your iPhone.")
            #endif
        case .finances:
            #if os(iOS)
            guard AppEntitlements.has("com.apple.developer.financekit") else {
                return .unavailable("FinanceKit needs an entitlement that Apple grants on request. This build of Fondation does not have it, so no financial data can be read.")
            }
            return .comingSoon("FinanceKit is allowed for this build, but the Finances connector is not built yet.")
            #else
            return .unavailable("FinanceKit is only available on iPhone.")
            #endif
        }
    }

    public func authorization(_ kind: DeviceConnectorKind, settings: ConnectorSettings) -> ConnectorAuthorization {
        switch kind {
        case .calendar: return Self.ek(EKEventStore.authorizationStatus(for: .event))
        case .reminders: return Self.ek(EKEventStore.authorizationStatus(for: .reminder))
        case .contacts:
            switch CNContactStore.authorizationStatus(for: .contacts) {
            case .notDetermined: return .notDetermined
            case .denied, .restricted: return .denied
            default: return .authorized
            }
        case .location:
            switch location.status {
            case .notDetermined: return .notDetermined
            case .denied, .restricted: return .denied
            default: return .authorized
            }
        case .health:
            return settings.healthRequested ? .authorized : .notDetermined
        case .passwords:
            return .authorized
        case .email, .finances:
            return .notDetermined
        }
    }

    private static func ek(_ s: EKAuthorizationStatus) -> ConnectorAuthorization {
        switch s {
        case .fullAccess: return .authorized
        case .notDetermined: return .notDetermined
        default: return .denied
        }
    }

    /// Demande la permission système. Vrai si le connecteur peut lire.
    public func requestAccess(_ kind: DeviceConnectorKind, settings: ConnectorSettings) async -> Bool {
        switch kind {
        case .calendar:
            let ok = (try? await events.requestFullAccessToEvents()) ?? false
            events = newEvents()
            return ok
        case .reminders:
            let ok = (try? await events.requestFullAccessToReminders()) ?? false
            events = newEvents()
            return ok
        case .contacts:
            return (try? await CNContactStore().requestAccess(for: .contacts)) ?? false
        case .location:
            await location.requestWhenInUse()
            return authorization(.location, settings: settings) == .authorized
        case .health:
            #if os(iOS)
            guard availability(.health) == .available else { return false }
            do {
                try await health.requestAuthorization(toShare: [], read: Self.healthReadTypes(settings.healthTypes))
                return true
            } catch {
                return false
            }
            #else
            return false
            #endif
        case .passwords:
            return true
        case .email, .finances:
            return false
        }
    }

    // MARK: Portée

    public struct NamedSource: Identifiable, Sendable, Equatable {
        public let id: String
        public let title: String
    }

    public func calendars() -> [NamedSource] {
        guard authorization(.calendar, settings: ConnectorSettings()) == .authorized else { return [] }
        return events.calendars(for: .event).map { NamedSource(id: $0.calendarIdentifier, title: $0.title) }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    public func reminderLists() -> [NamedSource] {
        guard authorization(.reminders, settings: ConnectorSettings()) == .authorized else { return [] }
        return events.calendars(for: .reminder).map { NamedSource(id: $0.calendarIdentifier, title: $0.title) }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    func scopeSummary(_ kind: DeviceConnectorKind, settings s: ConnectorSettings) -> String? {
        switch kind {
        case .calendar: return s.calendarIDs.map { "\($0.count) calendars" } ?? "All calendars"
        case .reminders: return s.reminderListIDs.map { "\($0.count) lists" } ?? "All lists"
        case .location: return s.precise ? "Precise" : "Approximate"
        case .contacts:
            var f = ["names"]
            if s.contactEmails { f.append("emails") }
            if s.contactPhones { f.append("phones") }
            return f.joined(separator: ", ")
        case .health: return s.healthTypes.compactMap { HealthType(rawValue: $0)?.title }.joined(separator: ", ")
        default: return nil
        }
    }

    // MARK: Lecture

    /// Exécute un outil et rend le JSON que l'agent recevra.
    public func run(tool: String, args: [String: Any], settings s: ConnectorSettings) async throws -> Data {
        let enc = JSONEncoder()
        enc.keyEncodingStrategy = .convertToSnakeCase
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        switch tool {
        case "calendar_events": return try enc.encode(calendarEvents(args, s))
        case "reminders_list": return try enc.encode(await reminders(args, s))
        case "contacts_search": return try enc.encode(try await contacts(args, s))
        case "location_current": return try enc.encode(try await currentLocation(s))
        case "health_summary": return try enc.encode(try await healthSummary(args, s))
        default: throw DeviceConnectorError("Unknown tool \(tool).")
        }
    }

    struct EventRow: Encodable { let title: String; let start: String; let end: String; let allDay: Bool; let location: String?; let calendar: String }
    struct EventsResult: Encodable { let count: Int; let rangeStart: String; let rangeEnd: String; let events: [EventRow] }

    static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.timeZone = .current
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func parseDate(_ v: Any?) -> Date? {
        guard let s = v as? String, !s.isEmpty else { return nil }
        let full = ISO8601DateFormatter()
        if let d = full.date(from: s) { return d }
        let day = ISO8601DateFormatter()
        day.formatOptions = [.withFullDate]
        day.timeZone = .current
        return day.date(from: s)
    }

    func calendarEvents(_ a: [String: Any], _ s: ConnectorSettings) throws -> EventsResult {
        guard authorization(.calendar, settings: s) == .authorized else { throw DeviceConnectorError("Calendar access is not allowed on this device.") }
        let cal = Calendar.current
        let start = Self.parseDate(a["start"]) ?? cal.startOfDay(for: Date())
        let days = min(31, max(1, (a["days"] as? Double).map(Int.init) ?? 7))
        var end = Self.parseDate(a["end"]) ?? cal.date(byAdding: .day, value: days, to: start)!
        if end <= start { end = cal.date(byAdding: .day, value: 1, to: start)! }
        if end.timeIntervalSince(start) > 62 * 86400 { end = start.addingTimeInterval(62 * 86400) }
        var calendars = events.calendars(for: .event)
        if let ids = s.calendarIDs { calendars = calendars.filter { ids.contains($0.calendarIdentifier) } }
        guard !calendars.isEmpty else { return EventsResult(count: 0, rangeStart: Self.iso.string(from: start), rangeEnd: Self.iso.string(from: end), events: []) }
        let pred = events.predicateForEvents(withStart: start, end: end, calendars: calendars)
        let rows = events.events(matching: pred).prefix(200).map { e in
            EventRow(title: e.title ?? "", start: Self.iso.string(from: e.startDate), end: Self.iso.string(from: e.endDate),
                     allDay: e.isAllDay, location: (e.location?.isEmpty ?? true) ? nil : e.location, calendar: e.calendar?.title ?? "")
        }
        return EventsResult(count: rows.count, rangeStart: Self.iso.string(from: start), rangeEnd: Self.iso.string(from: end), events: Array(rows))
    }

    struct ReminderRow: Encodable, Sendable { let title: String; let due: String?; let completed: Bool; let priority: Int; let list: String }
    struct RemindersResult: Encodable { let count: Int; let reminders: [ReminderRow] }

    func reminders(_ a: [String: Any], _ s: ConnectorSettings) async throws -> RemindersResult {
        guard authorization(.reminders, settings: s) == .authorized else { throw DeviceConnectorError("Reminders access is not allowed on this device.") }
        var lists = events.calendars(for: .reminder)
        if let ids = s.reminderListIDs { lists = lists.filter { ids.contains($0.calendarIdentifier) } }
        if let name = a["list"] as? String, !name.isEmpty {
            lists = lists.filter { $0.title.localizedCaseInsensitiveCompare(name) == .orderedSame }
        }
        let includeDone = (a["include_completed"] as? Bool) ?? false
        let limit = min(200, max(1, (a["limit"] as? Double).map(Int.init) ?? 50))
        guard !lists.isEmpty else { return RemindersResult(count: 0, reminders: []) }
        let pred = includeDone
            ? events.predicateForReminders(in: lists)
            : events.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: lists)
        let iso = Self.iso
        let rows: [ReminderRow] = await withCheckedContinuation { c in
            Self.fetchReminderRows(store: events, predicate: pred, iso: iso, into: c)
        }
        let out = Array(rows.prefix(limit))
        return RemindersResult(count: out.count, reminders: out)
    }

    /// EventKit appelle le bloc sur sa propre file (`com.apple.eventkit.reminders.search`) :
    /// formé dans cette classe `@MainActor`, il hériterait de l'isolation main actor et le
    /// contrôle d'isolation de Swift 6 ferait planter l'app. Fonction `nonisolated`, bloc
    /// `@Sendable` qui ne capture que des valeurs Sendable.
    nonisolated private static func fetchReminderRows(store: EKEventStore, predicate: NSPredicate, iso: ISO8601DateFormatter,
                                                      into c: CheckedContinuation<[ReminderRow], Never>) {
        let options = iso.formatOptions, zone = iso.timeZone
        let done: @Sendable ([EKReminder]?) -> Void = { found in
            // ISO8601DateFormatter n'est pas Sendable : copie locale dans le bloc.
            let iso = ISO8601DateFormatter()
            iso.formatOptions = options
            iso.timeZone = zone
            let mapped = (found ?? []).map { r in
                ReminderRow(title: r.title ?? "",
                            due: r.dueDateComponents?.date.map { iso.string(from: $0) },
                            completed: r.isCompleted, priority: r.priority, list: r.calendar?.title ?? "")
            }
            c.resume(returning: mapped)
        }
        _ = store.fetchReminders(matching: predicate, completion: done)
    }

    struct ContactRow: Encodable, Sendable { let name: String; let organization: String?; let emails: [String]?; let phones: [String]? }
    struct ContactsResult: Encodable { let count: Int; let contacts: [ContactRow] }

    func contacts(_ a: [String: Any], _ s: ConnectorSettings) async throws -> ContactsResult {
        guard authorization(.contacts, settings: s) == .authorized else { throw DeviceConnectorError("Contacts access is not allowed on this device.") }
        let query = ((a["query"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = min(25, max(1, (a["limit"] as? Double).map(Int.init) ?? 10))
        let wantEmails = s.contactEmails, wantPhones = s.contactPhones
        return try await Task.detached(priority: .userInitiated) {
            let store = CNContactStore()
            var keys: [CNKeyDescriptor] = [CNContactGivenNameKey as CNKeyDescriptor, CNContactFamilyNameKey as CNKeyDescriptor,
                                           CNContactOrganizationNameKey as CNKeyDescriptor, CNContactIdentifierKey as CNKeyDescriptor]
            if wantEmails { keys.append(CNContactEmailAddressesKey as CNKeyDescriptor) }
            if wantPhones { keys.append(CNContactPhoneNumbersKey as CNKeyDescriptor) }
            var found: [CNContact] = []
            if query.isEmpty {
                // Aperçu « Test » : les premiers contacts seulement.
                let req = CNContactFetchRequest(keysToFetch: keys)
                try store.enumerateContacts(with: req) { c, stop in
                    found.append(c)
                    if found.count >= limit { stop.pointee = true }
                }
            } else {
                var seen = Set<String>()
                var preds = [CNContact.predicateForContacts(matchingName: query)]
                if query.contains("@") && wantEmails { preds.append(CNContact.predicateForContacts(matchingEmailAddress: query)) }
                if wantPhones, query.filter(\.isNumber).count >= 4 {
                    preds.append(CNContact.predicateForContacts(matching: CNPhoneNumber(stringValue: query)))
                }
                for p in preds {
                    for c in try store.unifiedContacts(matching: p, keysToFetch: keys) where seen.insert(c.identifier).inserted {
                        found.append(c)
                    }
                }
            }
            let rows = found.prefix(limit).map { c in
                ContactRow(name: [c.givenName, c.familyName].filter { !$0.isEmpty }.joined(separator: " "),
                           organization: c.organizationName.isEmpty ? nil : c.organizationName,
                           emails: wantEmails ? c.emailAddresses.map { $0.value as String } : nil,
                           phones: wantPhones ? c.phoneNumbers.map { $0.value.stringValue } : nil)
            }
            return ContactsResult(count: rows.count, contacts: Array(rows))
        }.value
    }

    struct LocationResult: Encodable { let precision: String; let latitude: Double; let longitude: Double; let accuracyM: Int; let timestamp: String }

    func currentLocation(_ s: ConnectorSettings) async throws -> LocationResult {
        guard authorization(.location, settings: s) == .authorized else { throw DeviceConnectorError("Location access is not allowed on this device.") }
        let fix = try await location.current(precise: s.precise)
        let reduced = !s.precise || fix.reduced
        // Approximatif : arrondi à 0,01° (environ 1 km), en plus de la précision réduite du système.
        let round: (Double) -> Double = { reduced ? ($0 * 100).rounded() / 100 : $0 }
        return LocationResult(precision: reduced ? "approximate" : "precise",
                              latitude: round(fix.latitude), longitude: round(fix.longitude),
                              accuracyM: Int(reduced ? max(fix.accuracy, 1000) : fix.accuracy),
                              timestamp: Self.iso.string(from: fix.timestamp))
    }

    struct HealthDay: Encodable { let date: String; var steps: Int?; var sleepHours: Double?; var heartRateAvg: Int?; var workouts: Int?; var workoutMinutes: Int? }
    struct HealthResult: Encodable { let count: Int; let types: [String]; let days: [HealthDay] }

    func healthSummary(_ a: [String: Any], _ s: ConnectorSettings) async throws -> HealthResult {
        #if os(iOS)
        guard availability(.health) == .available else { throw DeviceConnectorError("Health is unavailable in this build of Fondation.") }
        let days = min(30, max(1, (a["days"] as? Double).map(Int.init) ?? 7))
        let cal = Calendar.current
        let end = cal.startOfDay(for: Date()).addingTimeInterval(86400)
        let start = cal.date(byAdding: .day, value: -days, to: end)!
        let dayFmt = DateFormatter()
        dayFmt.dateFormat = "yyyy-MM-dd"
        var out: [String: HealthDay] = [:]
        var d = start
        while d < end { let k = dayFmt.string(from: d); out[k] = HealthDay(date: k); d = cal.date(byAdding: .day, value: 1, to: d)! }
        let types = Set(s.healthTypes)
        let range = HKQuery.predicateForSamples(withStart: start, end: end)
        let interval = DateComponents(day: 1)

        if types.contains("steps") {
            let q = HKStatisticsCollectionQueryDescriptor(
                predicate: HKSamplePredicate.quantitySample(type: HKQuantityType(.stepCount), predicate: range),
                options: .cumulativeSum, anchorDate: start, intervalComponents: interval)
            if let coll = try? await q.result(for: health) {
                coll.enumerateStatistics(from: start, to: end) { st, _ in
                    let k = dayFmt.string(from: st.startDate)
                    if let v = st.sumQuantity()?.doubleValue(for: .count()) { out[k]?.steps = Int(v) }
                }
            }
        }
        if types.contains("heart_rate") {
            let q = HKStatisticsCollectionQueryDescriptor(
                predicate: HKSamplePredicate.quantitySample(type: HKQuantityType(.heartRate), predicate: range),
                options: .discreteAverage, anchorDate: start, intervalComponents: interval)
            if let coll = try? await q.result(for: health) {
                let bpm = HKUnit.count().unitDivided(by: .minute())
                coll.enumerateStatistics(from: start, to: end) { st, _ in
                    let k = dayFmt.string(from: st.startDate)
                    if let v = st.averageQuantity()?.doubleValue(for: bpm) { out[k]?.heartRateAvg = Int(v.rounded()) }
                }
            }
        }
        if types.contains("sleep") {
            let q = HKSampleQueryDescriptor(
                predicates: [.categorySample(type: HKCategoryType(.sleepAnalysis), predicate: range)],
                sortDescriptors: [])
            if let samples = try? await q.result(for: health) {
                let asleep: Set<Int> = [HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue, HKCategoryValueSleepAnalysis.asleepCore.rawValue,
                                        HKCategoryValueSleepAnalysis.asleepDeep.rawValue, HKCategoryValueSleepAnalysis.asleepREM.rawValue]
                for smp in samples where asleep.contains(smp.value) {
                    let k = dayFmt.string(from: smp.endDate)
                    let h = smp.endDate.timeIntervalSince(smp.startDate) / 3600
                    if var d = out[k] { d.sleepHours = ((d.sleepHours ?? 0) + h * 10).rounded() / 10; out[k] = d }
                }
            }
        }
        if types.contains("workouts") {
            let q = HKSampleQueryDescriptor(predicates: [.workout(range)], sortDescriptors: [])
            if let ws = try? await q.result(for: health) {
                for w in ws {
                    let k = dayFmt.string(from: w.startDate)
                    if var d = out[k] {
                        d.workouts = (d.workouts ?? 0) + 1
                        d.workoutMinutes = (d.workoutMinutes ?? 0) + Int(w.duration / 60)
                        out[k] = d
                    }
                }
            }
        }
        let list = out.values.sorted { $0.date < $1.date }
        return HealthResult(count: list.count, types: s.healthTypes, days: list)
        #else
        throw DeviceConnectorError("Health data lives on the iPhone.")
        #endif
    }

    #if os(iOS)
    static func healthReadTypes(_ types: [String]) -> Set<HKObjectType> {
        var out = Set<HKObjectType>()
        for t in types {
            switch t {
            case "steps": out.insert(HKQuantityType(.stepCount))
            case "heart_rate": out.insert(HKQuantityType(.heartRate))
            case "sleep": out.insert(HKCategoryType(.sleepAnalysis))
            case "workouts": out.insert(HKObjectType.workoutType())
            default: break
            }
        }
        return out
    }
    #endif
}

// MARK: - Position

struct LocationFix: Sendable {
    let latitude: Double
    let longitude: Double
    let accuracy: Double
    let timestamp: Date
    let reduced: Bool
}

/// Une lecture à la fois, « quand l'app est utilisée » seulement.
@MainActor
final class LocationReader: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var authWaiter: CheckedContinuation<Void, Never>?
    private var fixWaiter: CheckedContinuation<LocationFix, Error>?
    var onChange: (() -> Void)?

    override init() {
        super.init()
        manager.delegate = self
    }

    var status: CLAuthorizationStatus { manager.authorizationStatus }

    func requestWhenInUse() async {
        guard manager.authorizationStatus == .notDetermined else { return }
        await withCheckedContinuation { c in
            authWaiter = c
            manager.requestWhenInUseAuthorization()
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(60))
                self?.authWaiter?.resume()
                self?.authWaiter = nil
            }
        }
    }

    func current(precise: Bool) async throws -> LocationFix {
        if fixWaiter != nil { throw DeviceConnectorError("A location read is already running.") }
        manager.desiredAccuracy = precise ? kCLLocationAccuracyBest : kCLLocationAccuracyReduced
        return try await withCheckedThrowingContinuation { c in
            fixWaiter = c
            manager.requestLocation()
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(20))
                if let w = self?.fixWaiter {
                    self?.fixWaiter = nil
                    w.resume(throwing: DeviceConnectorError("No location fix in time."))
                }
            }
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let determined = manager.authorizationStatus != .notDetermined
        Task { @MainActor in
            if determined {
                self.authWaiter?.resume()
                self.authWaiter = nil
            }
            self.onChange?()
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let l = locations.last else { return }
        let fix = LocationFix(latitude: l.coordinate.latitude, longitude: l.coordinate.longitude,
                              accuracy: l.horizontalAccuracy, timestamp: l.timestamp,
                              reduced: manager.accuracyAuthorization == .reducedAccuracy)
        Task { @MainActor in
            self.fixWaiter?.resume(returning: fix)
            self.fixWaiter = nil
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let msg = error.localizedDescription
        Task { @MainActor in
            self.fixWaiter?.resume(throwing: DeviceConnectorError("Location failed: \(msg)"))
            self.fixWaiter = nil
        }
    }
}
