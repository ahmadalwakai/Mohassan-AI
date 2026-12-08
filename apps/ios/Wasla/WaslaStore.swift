import SwiftUI
import UIKit

/// The phone's whole state. It is a client of the cloud server, like the web: the server owns the conversations,
/// the brain, the request keys and the Windows grants; the phone shows them and sends the owner's taps.
@MainActor
final class WaslaStore: ObservableObject {
    enum Account: Equatable { case loading, signedOut, signedIn }

    // The account.
    @Published private(set) var account: Account = .loading
    @Published private(set) var email: String?
    @Published var signingIn = false
    @Published var errorMessage: String?
    @Published var foreground = true
    let origin = CloudDefaults.load()
    let pushNotifications = PushNotifications.shared
    private(set) var client: CloudClient?
    /// Bumped whenever the session changes; answers that belong to an older session are dropped.
    private(set) var sessionEpoch = 0

    // The chat. Logic in Mohassan.swift.
    @Published var chatList: [ChatSummary] = []
    @Published var pendingPushRoute: PushNotificationRoute?
    var visibleChatConversationID: String?
    @Published var conversation: ChatConversation?
    @Published var capabilities: ChatCapabilities?
    /// The server runs a resent request once when it carries the same key (`requestKeys` in the list).
    @Published var requestKeys = false
    @Published var draft = ""
    @Published var sending = false
    /// The one changing request whose outcome is not settled yet; nothing new is sent until it is.
    @Published var pending: PendingRequest?
    @Published var attachments: [ChatAttachment] = []
    @Published var uploading = false
    @Published var imagesAvailable = false
    @Published var secureBusy = false
    @Published var images: [String: UIImage] = [:]
    var watchTask: Task<Void, Never>?
    var watchID = 0
    var chatEpoch = 0

    /// The account's role (GET /api/access). Reply ratings are the owner's; the server refuses them to members, so they
    /// are not shown to them. The last known role is kept so the owner's buttons do not blink at launch.
    @Published private(set) var isOwner = UserDefaults.standard.bool(forKey: "mohassan.account.owner")

    // Smart monitors. The server owns the schedule and observations.
    @Published var monitorListCapability = false
    @Published private(set) var accountMonitors: [MonitorCard]?
    @Published private(set) var monitorListLoading = false
    @Published private(set) var monitorListProblem: String?
    @Published private(set) var monitorActionIDs: Set<String> = []
    @Published private(set) var monitorActionProblems: [String: String] = [:]
    private var monitorListRevision = 0

    /// The owner's PC agent screen. Logic below.
    @Published var pc = PcAgentState()

    private let defaults = UserDefaults.standard
    private let emailKey = "mohassan.account.email"

    private let ownerKey = "mohassan.account.owner"

    var signedIn: Bool { account == .signedIn }

    /// Reads the account's role; a failed read keeps the last known one.
    func loadAccess() async {
        struct Access: Decodable { let role: String? }
        guard let client else { return }
        let epoch = sessionEpoch
        do {
            let access: Access = try await client.get("/api/access")
            guard epoch == sessionEpoch, signedIn else { return }
            isOwner = access.role == "owner"
            defaults.set(isOwner, forKey: ownerKey)
        } catch {
            // A late reply of an earlier session must not end the current one.
            guard epoch == sessionEpoch else { return }
            if let failure = error as? WaslaError, case .signedOut = failure { show(failure); return }
        }
    }

    func start() async {
        defer { if !signedIn { pendingPushRoute = nil } }
        // The app's earlier version talked to the PC directly; its pairing and saved requests mean nothing now.
        await SessionVault.shared.forgetLegacyPairing()
        for key in ["wasla.server.identity", "wasla.pending.image", "wasla.last.image", "wasla.mohassan.request"] { defaults.removeObject(forKey: key) }
        do {
            guard let cookie = try await SessionVault.shared.read() else { account = .signedOut; return }
            let signedInClient = CloudClient(origin: origin, cookie: cookie)
            client = signedInClient
            email = defaults.string(forKey: emailKey)
            account = .signedIn
            pushNotifications.connect(signedInClient, email: email)
            restorePending()
            Task { await self.loadAccess() }
            await loadChatList()
            guard signedIn else { return }
            resumePending()
            Task { await self.checkImages() }
        } catch {
            account = .signedOut
            show(error)
        }
    }

    func signIn(email typed: String, password: String) async {
        let address = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !signingIn, !address.isEmpty, !password.isEmpty else { return }
        signingIn = true
        defer { signingIn = false }
        do {
            let (cookie, reply) = try await CloudClient(origin: origin, cookie: nil).signIn(email: address, password: password)
            try await SessionVault.shared.save(cookie)
            sessionEpoch += 1
            let signedInClient = CloudClient(origin: origin, cookie: cookie)
            client = signedInClient
            let shown = reply.user?.email ?? address
            email = shown
            defaults.set(shown, forKey: emailKey)
            isOwner = false
            defaults.removeObject(forKey: ownerKey)
            account = .signedIn
            pushNotifications.connect(signedInClient, email: email)
            Task { await self.loadAccess() }
            await loadChatList()
            guard signedIn else { return }
            Task { await self.checkImages() }
        } catch { show(error) }
    }

    /// Ends the session here and on the server.
    func signOut() async {
        let old = client
        let cleanup = pushNotifications.disconnect(unregister: true)
        endSession()
        await cleanup?.value
        await old?.signOut()
    }

    /// The server no longer knows this session (it expired, or was ended elsewhere).
    func signedOutByServer() {
        guard account == .signedIn else { return }
        pushNotifications.disconnect(unregister: false)
        endSession()
        errorMessage = WaslaError.signedOut.localizedDescription
    }

    private func endSession() {
        sessionEpoch += 1
        chatEpoch += 1
        stopWatching()
        client = nil
        account = .signedOut
        pendingPushRoute = nil; visibleChatConversationID = nil
        conversation = nil; chatList = []; capabilities = nil; requestKeys = false
        monitorListCapability = false
        accountMonitors = nil; monitorListLoading = false; monitorListProblem = nil
        monitorActionIDs = []; monitorActionProblems = [:]
        pc = PcAgentState()
        pending = nil; savePending(); sending = false; secureBusy = false
        attachments = []; uploading = false; images = [:]; draft = ""
        defaults.removeObject(forKey: emailKey)
        defaults.removeObject(forKey: ownerKey)
        isOwner = false
        email = nil
        Task { try? await SessionVault.shared.delete() }
    }

    func sceneChanged(active: Bool) {
        foreground = active
        guard signedIn else { return }
        if active { pushNotifications.refreshSettings() }
        chatSceneChanged(active: active)
        if active { Task { await self.loadAccess() } }
    }

    func show(_ error: Error) {
        if error is CancellationError { return }
        if let failure = error as? URLError {
            if failure.code == .cancelled { return }
            if [.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .timedOut, .dnsLookupFailed].contains(failure.code) {
                errorMessage = "تعذّر الوصول إلى الخادم. تحقق من اتصال الهاتف بالإنترنت."
                return
            }
        }
        if let failure = error as? WaslaError, case .signedOut = failure { signedOutByServer(); return }
        errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

// MARK: - Smart monitors

extension WaslaStore {
    var smartMonitorsAvailable: Bool {
        if let conversation { return conversation.capabilities?.smartMonitors == true }
        return monitorListCapability
    }

    func loadMonitors() async {
        guard let client, smartMonitorsAvailable, !monitorListLoading else { return }
        let epoch = sessionEpoch
        monitorListLoading = true
        monitorListProblem = nil
        defer { if epoch == sessionEpoch { monitorListLoading = false } }

        while !Task.isCancelled, epoch == sessionEpoch, smartMonitorsAvailable {
            let revision = monitorListRevision
            do {
                let reply: MonitorList = try await client.get("/api/chat/monitors")
                guard !Task.isCancelled, epoch == sessionEpoch, smartMonitorsAvailable else { return }
                // A decision may have returned while this list read was in flight.
                guard revision == monitorListRevision else { continue }
                accountMonitors = MonitorDecision.settingsOrder(reply.monitors)
            } catch {
                guard !Task.isCancelled, epoch == sessionEpoch, smartMonitorsAvailable else { return }
                if let failure = error as? WaslaError, case .signedOut = failure { show(failure); return }
                monitorListProblem = monitorErrorText(error)
            }
            return
        }
    }

    func changeMonitor(_ card: MonitorCard, action: MonitorAction) {
        guard let client, smartMonitorsAvailable, card.status.actions.contains(action),
              UUID(uuidString: card.id) != nil, UUID(uuidString: card.conversationId) != nil,
              monitorActionIDs.insert(card.id).inserted else { return }
        monitorActionProblems.removeValue(forKey: card.id)
        let epoch = sessionEpoch
        let key = UUID().uuidString.lowercased()
        let base = "/api/chat/monitors"
        let path = action == .approve ? base : "\(base)/\(card.id)/\(action.rawValue)"

        Task {
            guard epoch == self.sessionEpoch else { return }
            defer { if epoch == self.sessionEpoch { self.monitorActionIDs.remove(card.id) } }
            do {
                let body = action == .approve ? try JSONEncoder().encode(MonitorApprove(proposalId: card.id)) : Data("{}".utf8)
                let reply = try await client.send(path, method: "POST", body: body, key: key)
                guard epoch == self.sessionEpoch else { return }
                let changed = try JSONDecoder().decode(MonitorCard.self, from: reply.data)
                guard changed.id == card.id, changed.conversationId == card.conversationId else { throw WaslaError.invalidResponse }
                self.applyMonitorChange(changed)
            } catch {
                guard epoch == self.sessionEpoch else { return }
                let message = self.monitorErrorText(error, action: action)
                switch SendOutcome.of(error) {
                case .signedOut:
                    self.show(error)
                case .notDone:
                    if card.status == .proposed, self.visibleChatConversationID == card.conversationId {
                        self.errorMessage = message
                    } else {
                        self.monitorActionProblems[card.id] = message
                    }
                    if let failure = error as? WaslaError, case .server(_, _, let code) = failure,
                       code == "MONITOR_NOT_PROPOSED" || code == "MONITOR_STATUS_CONFLICT" {
                        await self.refreshMonitorState(conversationID: card.conversationId, epoch: epoch)
                    }
                case .inProgress, .unknown:
                    // These routes return a card but do not record request keys in the pinned server.
                    // Read the state after an uncertain reply so a replay cannot overwrite a later decision.
                    self.monitorActionProblems[card.id] = "لم يتأكد حفظ القرار. راجع حالة المراقبة قبل إعادة المحاولة."
                    if self.visibleChatConversationID == card.conversationId, card.status == .proposed {
                        self.errorMessage = self.monitorActionProblems[card.id]
                    }
                    await self.refreshMonitorState(conversationID: card.conversationId, epoch: epoch)
                }
            }
        }
    }

    private func refreshMonitorState(conversationID: String, epoch: Int) async {
        // A list read started before this decision may contain the previous state.
        monitorListRevision += 1
        if conversation?.id == conversationID {
            stopWatching()
            await refreshConversation(conversationID)
            guard epoch == sessionEpoch else { return }
            watch()
        }
        if accountMonitors != nil { await loadMonitors() }
    }

    private func applyMonitorChange(_ card: MonitorCard) {
        monitorListRevision += 1
        if var cards = accountMonitors {
            if let index = cards.firstIndex(where: { $0.id == card.id }) { cards[index] = card }
            else { cards.insert(card, at: 0) }
            accountMonitors = MonitorDecision.settingsOrder(cards)
        }
        guard var detail = conversation, detail.id == card.conversationId,
              detail.capabilities?.smartMonitors == true else { return }
        // Discard a held snapshot that may have been read before the decision.
        stopWatching()
        if detail.monitorProposal?.id == card.id, card.status != .proposed { detail.monitorProposal = nil }
        var cards = detail.monitors ?? []
        if let index = cards.firstIndex(where: { $0.id == card.id }) { cards[index] = card }
        else if card.status != .proposed { cards.insert(card, at: 0) }
        detail.monitors = cards
        present(detail)
    }

    private func monitorErrorText(_ error: Error, action: MonitorAction? = nil) -> String {
        if let failure = error as? WaslaError, case .server(let status, _, let code) = failure {
            return MonitorDecision.errorText(status: status, code: code, action: action)
        }
        return MonitorDecision.errorText(status: 0, code: nil, action: action)
    }
}

// MARK: - The owner's PC agent

/// Everything the computer screen holds. Signing out replaces it with an empty one.
struct PcAgentState {
    var status: PcAgentStatus?
    /// The opened request with its commands.
    var detail: PcAgentRequest?
    var chosenID: String?
    var draft = ""
    /// A request whose arrival is not confirmed yet. It keeps its id, so sending it again cannot run it twice.
    var pending: PcAgentSubmit?
    var sending = false
    var stopping = false
    /// Stop was tapped while a request was still on its way, so it is posted once more after delivery.
    var stopAfterSend = false
    /// The switch position being saved.
    var switching: Bool?
    /// Why the last read failed; the last known state stays on screen.
    var readProblem: String?
    /// Why the last tap failed.
    var actionProblem: String?
    /// Bumped by every change this phone makes, so a read that started before it is dropped.
    var revision = 0

    var focusID: String? { status?.focus(chosenID) }
    var hasWork: Bool { sending || pending != nil || (status?.requests.contains(where: { $0.active }) ?? false) }
}

extension WaslaStore {
    /// Runs while the computer screen is visible and the app is in front; leaving either cancels it.
    func watchPcAgent() async {
        while !Task.isCancelled, signedIn, isOwner, foreground {
            await refreshPcAgent()
            do { try await Task.sleep(for: .seconds(pc.hasWork ? 2 : 5)) } catch { return }
        }
    }

    func refreshPcAgent() async {
        guard let client, signedIn, isOwner else { return }
        let epoch = sessionEpoch
        let revision = pc.revision
        do {
            let status: PcAgentStatus = try await client.get("/api/pc-agent")
            guard !Task.isCancelled, epoch == sessionEpoch, revision == pc.revision else { return }
            if pc.status != status { pc.status = status }
            // The list shows a request whose reply was lost: it arrived.
            if !pc.sending, let pending = pc.pending, let found = status.requests.first(where: { $0.id == pending.id }) {
                acceptPcRequest(found)
                return
            }
            if let id = pc.focusID, UUID(uuidString: id) != nil {
                let detail: PcAgentRequest = try await client.get("/api/pc-agent/requests/\(id)")
                guard !Task.isCancelled, epoch == sessionEpoch, revision == pc.revision, pc.focusID == id else { return }
                if pc.detail != detail { pc.detail = detail }
            }
            if pc.readProblem != nil { pc.readProblem = nil }
        } catch {
            guard !Task.isCancelled, epoch == sessionEpoch, revision == pc.revision else { return }
            if let failure = error as? WaslaError, case .signedOut = failure { show(failure); return }
            pc.readProblem = pcErrorText(error)
        }
    }

    func choosePcRequest(_ id: String) {
        pc.chosenID = id
        pc.revision += 1
        Task { await self.refreshPcAgent() }
    }

    func setPcAgent(on: Bool) {
        guard let client, isOwner, pc.switching == nil else { return }
        pc.switching = on
        pc.actionProblem = nil
        pc.revision += 1
        let epoch = sessionEpoch
        Task {
            guard epoch == self.sessionEpoch else { return }
            do {
                let reply: PcAgentSwitch = try await client.post("/api/pc-agent", body: PcAgentSwitch(on: on))
                guard epoch == self.sessionEpoch else { return }
                self.pc.revision += 1
                self.pc.status?.on = reply.on
                // Turning it off stops everything on the server; an unconfirmed request must not be sent later.
                if !reply.on, !self.pc.sending { self.pc.pending = nil }
            } catch {
                guard epoch == self.sessionEpoch else { return }
                self.pcActionFailed(error)
            }
            guard epoch == self.sessionEpoch else { return }
            self.pc.switching = nil
            await self.refreshPcAgent()
        }
    }

    func sendPcRequest() {
        let text = pc.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isOwner, pc.pending == nil, !pc.sending, !text.isEmpty, text.utf16.count <= PcAgentSubmit.limit else { return }
        pc.pending = PcAgentSubmit(id: UUID().uuidString.lowercased(), text: text)
        deliverPcRequest(again: false)
    }

    /// The same id and text as the first time.
    func resendPcRequest() { deliverPcRequest(again: true) }

    /// Forgets an unconfirmed request; its text stays in the box.
    func dropPcRequest() {
        guard !pc.sending else { return }
        pc.pending = nil
        pc.actionProblem = nil
    }

    private func deliverPcRequest(again: Bool) {
        guard let client, isOwner, let request = pc.pending, !pc.sending else { return }
        pc.sending = true
        pc.actionProblem = nil
        pc.revision += 1
        let epoch = sessionEpoch
        Task {
            guard epoch == self.sessionEpoch else { return }
            do {
                let reply: PcAgentRequest = try await client.post("/api/pc-agent/requests", body: request)
                guard epoch == self.sessionEpoch else { return }
                self.acceptPcRequest(reply)
            } catch {
                guard epoch == self.sessionEpoch else { return }
                switch SendOutcome.of(error) {
                case .signedOut:
                    self.show(error)
                case .notDone:
                    guard again else {
                        self.pc.pending = nil
                        self.pcActionFailed(error)
                        break
                    }
                    // A refused resend does not say what happened to the first send (the server checks the switch
                    // before the id), so read the request itself.
                    do {
                        let found: PcAgentRequest = try await client.get("/api/pc-agent/requests/\(request.id)")
                        guard epoch == self.sessionEpoch else { return }
                        self.acceptPcRequest(found)
                    } catch let lookup {
                        guard epoch == self.sessionEpoch else { return }
                        if let failure = lookup as? WaslaError, case .server(404, _, _) = failure { self.pc.pending = nil }
                        self.pcActionFailed(error)
                    }
                case .inProgress, .unknown:
                    self.pc.actionProblem = "لم يتأكد وصول الطلب. أعد إرساله، ولن يُنفّذ مرتين."
                }
            }
            guard epoch == self.sessionEpoch else { return }
            if self.pc.stopAfterSend {
                // The first Stop may have reached the server before this request did.
                self.pc.stopAfterSend = false
                do {
                    _ = try await client.send("/api/pc-agent/stop", method: "POST", body: Data("{}".utf8))
                    guard epoch == self.sessionEpoch else { return }
                    self.pc.pending = nil
                } catch {
                    guard epoch == self.sessionEpoch else { return }
                    self.pcActionFailed(error)
                }
                self.pc.revision += 1
            }
            self.pc.sending = false
            await self.refreshPcAgent()
        }
    }

    private func acceptPcRequest(_ request: PcAgentRequest) {
        pc.revision += 1
        pc.sending = false
        pc.pending = nil
        pc.draft = ""
        pc.actionProblem = nil
        pc.chosenID = request.id
        if request.steps != nil { pc.detail = request }
        if pc.status?.requests.contains(where: { $0.id == request.id }) == false { pc.status?.requests.insert(request, at: 0) }
    }

    /// Stops the running request and everything waiting.
    func stopPcAgent() {
        guard let client, isOwner, !pc.stopping else { return }
        pc.stopping = true
        if pc.sending { pc.stopAfterSend = true }
        pc.actionProblem = nil
        pc.revision += 1
        let epoch = sessionEpoch
        Task {
            guard epoch == self.sessionEpoch else { return }
            do {
                _ = try await client.send("/api/pc-agent/stop", method: "POST", body: Data("{}".utf8))
                guard epoch == self.sessionEpoch else { return }
                self.pc.revision += 1
                if !self.pc.sending { self.pc.pending = nil }
            } catch {
                guard epoch == self.sessionEpoch else { return }
                self.pcActionFailed(error)
            }
            guard epoch == self.sessionEpoch else { return }
            self.pc.stopping = false
            await self.refreshPcAgent()
        }
    }

    private func pcActionFailed(_ error: Error) {
        if let failure = error as? WaslaError, case .signedOut = failure { show(failure); return }
        pc.actionProblem = pcErrorText(error)
    }

    private func pcErrorText(_ error: Error) -> String {
        if error is URLError { return "تعذّر الوصول إلى الخادم. تحقق من اتصال الهاتف بالإنترنت." }
        if let failure = error as? WaslaError, case .server(404, _, let code) = failure, code?.hasPrefix("PC_AGENT_") != true {
            return "الخادم لا يدعم هذه الميزة بعد."
        }
        return (error as? WaslaError)?.errorDescription ?? "وصل رد غير متوقع من الخادم."
    }
}
