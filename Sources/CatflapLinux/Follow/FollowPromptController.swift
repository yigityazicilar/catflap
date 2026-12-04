import CGtk
import CAdwaita
import CGtkShim
import CatflapCore
import Foundation

/// GTK-thread-owned nonmodal questions. Core identity and lifetime scope every answer.
final class FollowPromptController: @unchecked Sendable {
    private struct Entry { let window: OpaquePointer; let lifetime: UUID }
    private var entries: [String: Entry] = [:]
    private let follow: FollowService
    private let tasks: FollowEffectTasks
    init(follow: FollowService, tasks: FollowEffectTasks) { self.follow = follow; self.tasks = tasks }
    func present(_ prompt: FollowPrompt, name: String, lease: FollowEffectLease) -> FollowEffectResult {
        let window = opaque(gtk_window_new())
        gtk_window_set_title(window.cast(), prompt.kind == "open" ? "Open a link?" : "Allow clipboard follow?")
        gtk_window_set_modal(window.cast(), 0)
        gtk_window_set_default_size(window.cast(), 420, 180)
        let box = opaque(gtk_box_new(GTK_ORIENTATION_VERTICAL, 12))
        for setter in [gtk_widget_set_margin_top, gtk_widget_set_margin_bottom, gtk_widget_set_margin_start, gtk_widget_set_margin_end] { setter(box.cast(), 20) }
        let text = prompt.kind == "open" ? "Open this link from \(name)?\n\(prompt.url ?? "")" : "Allow \(name) to replace this device’s clipboard?"
        let label = opaque(gtk_label_new(text))
        gtk_label_set_wrap(label, 1)
        gtk_box_append(box.cast(), label.cast())
        let buttons = opaque(gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8))
        let refuse = opaque(gtk_button_new_with_label("Not now"))
        let allow = opaque(gtk_button_new_with_label(prompt.kind == "open" ? "Open" : "Allow"))
        gtk_widget_add_css_class(allow.cast(), "suggested-action")
        gtk_box_append(buttons.cast(), refuse.cast()); gtk_box_append(buttons.cast(), allow.cast())
        gtk_box_append(box.cast(), buttons.cast()); gtk_window_set_child(window.cast(), box.cast())
        for (button, answer) in [(refuse, false), (allow, true)] {
            GLib.connect(button, "clicked", Int32(CF_SHAPE_VOID)) { [weak self] _ in self?.answer(prompt, allow: answer, lifetime: lease.lifetimeID) }
        }
        GLib.connect(window, "close-request", Int32(CF_SHAPE_BOOL)) { [weak self] event in
            event.pointee.result = 1
            self?.answer(prompt, allow: false, lifetime: lease.lifetimeID)
        }
        let result = lease.commit {
            // One window per prompt id, whatever lifetime showed the old one: a window left
            // behind would ignore its close button and no retire could reach it.
            if let replaced = entries.removeValue(forKey: prompt.id) { gtk_window_destroy(replaced.window.cast()) }
            entries[prompt.id] = Entry(window: window, lifetime: lease.lifetimeID)
            gtk_window_present(window.cast())
        }
        if result == .rejected { gtk_window_destroy(window.cast()) }
        return result
    }
    private func answer(_ prompt: FollowPrompt, allow: Bool, lifetime: UUID) {
        guard entries[prompt.id]?.lifetime == lifetime else { return }
        withdraw(id: prompt.id, lifetime: lifetime)
        let follow = follow
        tasks.launch(lifetime: lifetime) {
            // The core checks identity, deadline and permission epoch again.
            do { try await follow.answer(id: prompt.id, allow: allow) }
            catch { await follow.noteFailure(error) }
        }
    }
    func withdraw(id: String, lifetime: UUID) {
        guard let entry = entries[id], entry.lifetime == lifetime else { return }
        entries[id] = nil; gtk_window_destroy(entry.window.cast())
    }
    func retire(_ lifetime: UUID) {
        for id in Array(entries.keys) { withdraw(id: id, lifetime: lifetime) }
    }
    var count: Int { entries.count }
}
