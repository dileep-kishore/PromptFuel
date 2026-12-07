import AppKit
import Combine
import PromptFuelCore

@MainActor
final class AppModel: CollectionController, ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    private var clockObserver: NSObjectProtocol?
    private var observers: [NSObjectProtocol] = []

    override func stateWillChange() {
        objectWillChange.send()
    }

    override func didLoad(collecting: Bool) {
        clockObserver = NotificationCenter.default.addObserver(forName: .NSSystemClockDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.systemClockChanged() }
        }
        guard collecting else { return }
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.suspend() }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.resume() }
        })
    }

    override func stop() {
        super.stop()
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observers.removeAll()
        if let clockObserver { NotificationCenter.default.removeObserver(clockObserver) }
        clockObserver = nil
    }
}
