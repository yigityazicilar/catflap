import CGtk
import CDataControl

/// Raw X11 selection protocol on its own XCB connection. This deliberately does
/// not install Xlib error handlers: BadWindow/requestor loss is connection-local.
enum X11ClipboardPublisher {
    static func open(status: inout Int32) -> OpaquePointer? {
        guard DesktopSession.current == .x11, X11Connection.gdkIsX11,
              let display = gdk_display_get_default(), let name = gdk_display_get_name(display) else {
            status = 0; return nil
        }
        return cf_pub_open(2, name, &status)
    }
}
