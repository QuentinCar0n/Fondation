import Foundation

/// Machine-readable accessibility values of the E2E user bench (scripts/e2e-user/CONTRACT.md).
enum MobileE2E {
    /// Composer permission picker value -> contract runtime mode (`supervised` | `auto` | `full_access`).
    static func modeValue(_ permission: String) -> String {
        switch permission {
        case "supervised": return "supervised"
        case "full_access": return "full_access"
        default: return "auto"
        }
    }
}
