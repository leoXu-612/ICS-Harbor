import CoreGraphics
import Foundation

enum NativeWindowEvidence {
    enum Scope {
        case all
        case largeOnScreen

        var options: CGWindowListOption {
            switch self {
            case .all: return [.optionAll, .excludeDesktopElements]
            case .largeOnScreen: return [.optionOnScreenOnly, .excludeDesktopElements]
            }
        }
    }

    static func ownerPIDs(in scope: Scope) -> Set<Int32> {
        ownerPIDs(in: scope, rows: windowRows(in: scope) ?? [])
    }

    static func windowRows(in scope: Scope) -> [[String: Any]]? {
        // Window metadata only. No screen capture or Accessibility access.
        CGWindowListCopyWindowInfo(scope.options, kCGNullWindowID) as? [[String: Any]]
    }

    static func ownerPIDsByScope(rows: [[String: Any]]) -> (largeOnScreen: Set<Int32>, all: Set<Int32>) {
        // The all-window list also contains minimized and off-Space windows.
        // Only rows explicitly marked on-screen belong to the Launch scope.
        let onScreen = rows.filter { $0[kCGWindowIsOnscreen as String] as? Bool == true }
        return (ownerPIDs(in: .largeOnScreen, rows: onScreen), ownerPIDs(in: .all, rows: rows))
    }

    static func ownerPIDs(in scope: Scope, rows: [[String: Any]]) -> Set<Int32> {
        Set(rows.compactMap { row in
            guard row[kCGWindowLayer as String] as? Int == 0,
                  let pid = row[kCGWindowOwnerPID as String] as? Int32 else { return nil }
            if scope == .largeOnScreen {
                guard let bounds = row[kCGWindowBounds as String] as? [String: Any],
                      (bounds["Width"] as? Double ?? 0) > 120,
                      (bounds["Height"] as? Double ?? 0) > 100 else { return nil }
            }
            return pid
        })
    }
}
