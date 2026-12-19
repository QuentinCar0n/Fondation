/// Marker the helper writes into the `eventSourceUserData` field of every event it posts
/// (Task 18). The takeover detector ignores marked events: the helper's own clicks and keys
/// are never a takeover. `0x464F_4E44` is "FOND" in ASCII.
public enum EventMarker {
    public static let value: Int64 = 0x464F_4E44

    public static func isOwn(_ userData: Int64) -> Bool { userData == value }
}
