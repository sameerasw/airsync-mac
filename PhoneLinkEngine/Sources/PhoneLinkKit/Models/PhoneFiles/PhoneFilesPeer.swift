/// Which extension process the app's connection goes to, and what a process's request for a connection
/// calls for. A process posts its request when it has no connection, and the request can reach the app
/// after the app connected to that very process: closing that connection would fail the calls on it.
struct PhoneFilesPeer: Equatable {
    enum Answer: Equatable {
        /// The connection the app has, or is making, serves the request.
        case keep
        /// The app's connection goes to another process: it is closed and the app connects again.
        case replace
    }

    /// The process that answered the connection's first call; `nil` without a connection and until
    /// that answer.
    private(set) var process: String?
    /// The processes that asked while `process` was not known.
    private(set) var askers: Set<String> = []

    /// A process waits for a connection the app is not known to have given it.
    var hasRequests: Bool { !askers.isEmpty }

    /// `asker` asks for a connection.
    mutating func asked(by asker: String) -> Answer {
        guard let process else {
            askers.insert(asker)
            return .keep
        }

        return asker == process ? .keep : .replace
    }

    /// The process the connection reached answered its first call.
    mutating func answered(by process: String) -> Answer {
        let others = askers.subtracting([process])
        self.process = process
        askers = []

        return others.isEmpty ? .keep : .replace
    }
}
