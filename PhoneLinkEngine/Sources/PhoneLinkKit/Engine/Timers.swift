import Foundation

/// Runs actions on the main actor once a delay has passed. A model that waits takes one, so that its
/// tests decide when a delay has passed instead of sleeping through it.
@MainActor
public protocol Timers {
    /// Runs `action` once `delay` has passed, unless the returned timer is cancelled first.
    func after(_ delay: Duration, _ action: @escaping @MainActor () -> Void) -> any PendingTimer
}

/// An action a `Timers` has not run yet.
@MainActor
public protocol PendingTimer {
    /// Keeps the action from running; nothing once it has run.
    func cancel()
}

extension Task: PendingTimer where Success == Void, Failure == Never {}

/// Real time: each action waits in a task that sleeps for its delay.
public struct SleepingTimers: Timers {
    public init() {}

    public func after(_ delay: Duration, _ action: @escaping @MainActor () -> Void) -> any PendingTimer {
        Task { @MainActor in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            action()
        }
    }
}
