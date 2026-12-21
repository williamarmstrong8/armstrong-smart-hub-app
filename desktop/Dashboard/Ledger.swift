import Foundation

struct Account: Identifiable, Equatable, Sendable {
    enum Kind { case card, cash, invested }
    let id: String
    let name: String
    let institution: String
    let balance: Double
    let asOf: Date?
    let kind: Kind
    let last4: String?

    init(_ json: [String: Any]) {
        let raw = json["name"] as? String ?? "Account"
        id = raw
        institution = json["institution"] as? String ?? ""
        balance = Ledger.number(json["balance"])
        asOf = (json["balance_date"] as? String).flatMap(ISO8601.date)
        last4 = raw.firstMatch(of: #/\((\d{4})\)/#).map { String($0.1) }
        // "Brokerage ...5639 (5639)" → "Brokerage"
        name = raw.replacing(#/\s*\(\d{4}\)/#, with: "").replacing(#/\s*\.{3}\d+/#, with: "").replacingOccurrences(of: "®", with: "")
        let words = (raw + " " + institution).lowercased()
        if ["credit", "sapphire", "freedom", "venture", "discover", "american express"].contains(where: words.contains) {
            kind = .card
        } else if ["brokerage", "individual", "ira", "401", "fidelity"].contains(where: words.contains) {
            kind = .invested
        } else {
            kind = .cash
        }
    }

    /// Card art bundled with the app, by the card's name.
    var art: String? {
        let words = (name + " " + institution).lowercased()
        if words.contains("sapphire") { return "CardSapphireReserve" }
        if words.contains("venture") { return "CardVentureX" }
        if words.contains("blue cash") { return "CardBlueCashPreferred" }
        if words.contains("discover") { return "CardDiscoverIt" }
        return nil
    }
}

struct LedgerEntry: Identifiable, Equatable, Sendable {
    let id: String
    let payee: String
    let amount: Double
    let posted: Date
    let pending: Bool
    let account: String

    init?(_ json: [String: Any]) {
        guard let id = json["id"] as? String, let posted = (json["posted"] as? String).flatMap(ISO8601.date) else { return nil }
        let description = json["description"] as? String ?? ""
        // A card check that never becomes a charge.
        if description.localizedCaseInsensitiveContains("auth hold") { return nil }
        self.id = id
        self.posted = posted
        let payee = json["payee"] as? String ?? ""
        self.payee = payee.isEmpty ? description.capitalized : payee
        amount = Ledger.number(json["amount"])
        pending = json["pending"] as? Bool ?? false
        account = json["account"] as? String ?? ""
    }
}

struct Finances: Sendable {
    var accounts: [Account]
    var transactions: [LedgerEntry]

    var total: Double { accounts.reduce(0) { $0 + $1.balance } }
    var asOf: Date? { accounts.compactMap(\.asOf).max() }

    /// Charges on credit cards. Checking also carries rent, transfers and card payments, which would count twice.
    var charges: [LedgerEntry] {
        let cards = Set(accounts.filter { $0.kind == .card }.map(\.id))
        return transactions.filter { $0.amount < 0 && cards.contains($0.account) }
    }

    func spent(from: Date, to: Date) -> Double {
        charges.filter { $0.posted >= from && $0.posted < to }.reduce(0) { $0 - $1.amount }
    }

    var thisMonth: Double {
        spent(from: Calendar.current.dateInterval(of: .month, for: Date())!.start, to: .distantFuture)
    }

    /// Last month up to the same day, so the comparison is fair.
    var lastMonthSoFar: Double {
        let cal = Calendar.current
        let start = cal.dateInterval(of: .month, for: cal.date(byAdding: .month, value: -1, to: Date())!)!.start
        return spent(from: start, to: cal.date(byAdding: .month, value: -1, to: Date())!)
    }

    struct Day: Identifiable, Equatable { let day: Date; let spent: Double; var id: Date { day } }

    func daily(_ count: Int = 30) -> [Day] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let byDay = Dictionary(grouping: charges) { cal.startOfDay(for: $0.posted) }
        return (0..<count).reversed().map { back in
            let day = cal.date(byAdding: .day, value: -back, to: today)!
            return Day(day: day, spent: (byDay[day] ?? []).reduce(0) { $0 - $1.amount })
        }
    }

    struct Merchant: Identifiable { let name: String; let spent: Double; let visits: Int; var id: String { name } }

    var topMerchants: [Merchant] {
        let start = Calendar.current.dateInterval(of: .month, for: Date())!.start
        return Dictionary(grouping: charges.filter { $0.posted >= start }, by: \.payee)
            .map { Merchant(name: $0.key, spent: $0.value.reduce(0) { $0 - $1.amount }, visits: $0.value.count) }
            .sorted { $0.spent > $1.spent }
    }
}

/// Reads the synced finance ledger through ~/finance-tracker's own local server (the one Claude
/// uses), so the database password stays in that project and never enters this app.
/// Only its read tools are called.
enum Ledger {
    static func number(_ value: Any?) -> Double {
        if let n = value as? NSNumber { return n.doubleValue }
        return (value as? String).flatMap(Double.init) ?? 0
    }

    private static var node: String? {
        let nvm = Shell.home.appendingPathComponent(".nvm/versions/node")
        let versions = ((try? FileManager.default.contentsOfDirectory(atPath: nvm.path)) ?? [])
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
        return Shell.find(versions.map { "\(nvm.path)/\($0)/bin/node" } + ["/opt/homebrew/bin/node", "/usr/local/bin/node"])
    }

    static func load() async throws -> Finances {
        let cal = Calendar.current
        let start = cal.dateInterval(of: .month, for: cal.date(byAdding: .month, value: -1, to: Date())!)!.start
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.dateFormat = "yyyy-MM-dd"

        // The ledger answers at most 80 at a time, so ask in short windows.
        var calls: [(String, [String: Any])] = [("get_balances", [:])]
        var from = start
        while from <= Date() {
            let to = cal.date(byAdding: .day, value: 4, to: from)!
            calls.append(("search_transactions", ["from": day.string(from: from), "to": day.string(from: to), "limit": 80]))
            from = to
        }
        let answers = try await call(calls)
        let accounts = (answers[0]["accounts"] as? [[String: Any]] ?? []).map(Account.init)
        guard !accounts.isEmpty else { throw HubError(message: "The ledger has no accounts yet.") }
        var seen = Set<String>()
        let transactions = answers.dropFirst()
            .flatMap { $0["transactions"] as? [[String: Any]] ?? [] }
            .compactMap(LedgerEntry.init)
            .filter { seen.insert($0.id).inserted }
            .sorted { $0.posted > $1.posted }
        return Finances(accounts: accounts, transactions: transactions)
    }

    /// Starts the server, makes the calls and shuts it down.
    private static func call(_ calls: [(String, [String: Any])]) async throws -> [[String: Any]] {
        let project = Shell.home.appendingPathComponent("finance-tracker")
        let script = project.appendingPathComponent("scripts/finance-mcp.mjs").path
        guard FileManager.default.fileExists(atPath: script), let node else {
            throw HubError(message: "The finance-tracker project isn't on this Mac.")
        }
        let payloads = try calls.enumerated().map { i, c in
            try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": i + 1, "method": "tools/call",
                                                        "params": ["name": c.0, "arguments": c.1]] as [String: Any])
        }
        return try await withCheckedThrowingContinuation { done in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: node)
                process.arguments = ["--env-file=.env.local", script]
                process.currentDirectoryURL = project
                process.environment = Shell.environment
                let input = Pipe(), output = Pipe()
                process.standardInput = input
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                do { try process.run() } catch { return done.resume(throwing: error) }
                // A server that dies early closes the pipe; that should be an error, not a crash.
                _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 45, execute: watchdog)
                defer { watchdog.cancel(); if process.isRunning { process.terminate() } }

                func send(_ data: Data) { try? input.fileHandleForWriting.write(contentsOf: data + Data("\n".utf8)) }
                var buffer = Data()
                var answers: [Int: [String: Any]] = [:]
                var failure: String?
                /// Reads until `count` of our calls (or the hello, id 0) are answered; false if the server went away.
                func read(until finished: () -> Bool) -> Bool {
                    while !finished() {
                        let chunk = output.fileHandleForReading.availableData
                        if chunk.isEmpty { return false }
                        buffer.append(chunk)
                        while let end = buffer.firstIndex(of: 10) {
                            let line = Data(buffer[buffer.startIndex..<end])
                            buffer = Data(buffer[(end + 1)...])
                            guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let id = json["id"] as? Int else { continue }
                            let result = json["result"] as? [String: Any]
                            let text = ((result?["content"] as? [[String: Any]])?.first)?["text"] as? String
                            if id > 0, json["error"] != nil || result?["isError"] as? Bool == true { failure = "The ledger couldn't answer." }
                            answers[id] = text.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
                        }
                    }
                    return true
                }

                send(Data(#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"armstrong-hub","version":"2.0"}}}"#.utf8))
                guard read(until: { answers[0] != nil }) else {
                    return done.resume(throwing: HubError(message: "The finance ledger didn't start."))
                }
                send(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
                payloads.forEach(send)
                guard read(until: { answers.count == payloads.count + 1 }) else {
                    return done.resume(throwing: HubError(message: "The finance ledger stopped answering."))
                }
                if let failure { return done.resume(throwing: HubError(message: failure)) }
                done.resume(returning: (1...payloads.count).map { answers[$0] ?? [:] })
            }
        }
    }
}
