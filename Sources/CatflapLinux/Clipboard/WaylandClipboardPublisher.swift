import CDataControl
import Foundation

/// Separate named connection; never borrow the serial-owner capture connection,
/// consume GTK's WAYLAND_SOCKET or assume an unadvertised data-control protocol.
enum WaylandClipboardPublisher {
    static func open(status: inout Int32, displayName: String? = nil) -> OpaquePointer? {
        guard DesktopSession.current == .wayland,
              let name = displayName ?? ProcessInfo.processInfo.environment["WAYLAND_DISPLAY"], !name.isEmpty else {
            status = 0; return nil
        }
        return cf_pub_open(1, name, &status)
    }
}
