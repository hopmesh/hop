import Foundation

// Selection changes and the discovery-to-connect decision use the same lock.
final class MeshRadioSelection {
    private let lock = NSLock()
    private var selected: UUID?

    func get() -> UUID? {
        lock.lock()
        defer { lock.unlock() }
        return selected
    }

    @discardableResult
    func set(_ id: UUID?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard selected != id else { return false }
        selected = id
        return true
    }

    func discovered(_ id: UUID, inventory: Bool, connect: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard !inventory, selected == id else { return }
        connect()
    }
}
