import Foundation
import SwiftUI

@MainActor
final class LeafyChatViewModel: ObservableObject {
    @Published var messages: [LeafyMessage] = []
    @Published var isThinking: Bool = false
    @Published var inputText: String = ""
    @Published var archiveDates: [Date] = []
    @Published var showArchive: Bool = false
    @Published var selectedArchiveDate: Date?

    private let calendar = Calendar.current
    private let archiveService: LeafyArchiveService
    private let aiService: LeafyAIService
    private let appState: AppState
    private var currentConversationDay: Date
    private var clearObserver: NSObjectProtocol?

    init(appState: AppState, archiveService: LeafyArchiveService = LeafyArchiveService(), aiService: LeafyAIService = LeafyAIService()) {
        self.appState = appState
        self.archiveService = archiveService
        self.aiService = aiService
        self.currentConversationDay = Calendar.current.startOfDay(for: Date())
        loadTodayChat()
        clearObserver = NotificationCenter.default.addObserver(
            forName: .leafyClearToday,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.clearTodaysChat()
            }
        }
    }

    deinit {
        if let clearObserver { NotificationCenter.default.removeObserver(clearObserver) }
    }

    func loadTodayChat() {
        currentConversationDay = calendar.startOfDay(for: Date())
        messages = archiveService.loadChat(for: currentConversationDay)
        archiveDates = archiveService.listArchivedDates()
        ensureWelcomeMessage()
    }

    func sendUserMessage(_ text: String) {
        archiveTodayChatIfNeeded()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isThinking else { return }

        let userMessage = LeafyMessage(text: trimmed, isUser: true)
        messages.append(userMessage)
        inputText = ""
        persistToday()

        receiveLeafyResponse(for: trimmed)
    }

    func receiveLeafyResponse(for text: String) {
        isThinking = true

        let context = LeafyContext.build(from: appState, recentMessages: messages)
        aiService.generateResponse(for: text, context: context) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isThinking = false
                switch result {
                case .success(let reply):
                    let leafy = LeafyMessage(text: reply, isUser: false)
                    self.messages.append(leafy)
                case .failure(let error):
                    let context = LeafyContext.build(from: self.appState, recentMessages: self.messages)
                    let offlineDraft = self.aiService.localDraft(for: text, context: context)
                    let prefix = self.fallbackLead(for: error)
                    let fallback = LeafyMessage(
                        text: "\(prefix) \(offlineDraft)",
                        isUser: false
                    )
                    self.messages.append(fallback)
                }
                self.persistToday()
            }
        }
    }

    func archiveTodayChatIfNeeded() {
        let today = calendar.startOfDay(for: Date())
        guard !calendar.isDate(today, inSameDayAs: currentConversationDay) else { return }
        archiveService.saveChat(for: currentConversationDay, messages: messages)
        currentConversationDay = today
        messages = []
        ensureWelcomeMessage()
        archiveDates = archiveService.listArchivedDates()
    }

    func openArchive() {
        showArchive = true
        archiveDates = archiveService.listArchivedDates()
    }

    /// Removes today's messages and persists an empty chat.
    func clearTodaysChat() {
        messages.removeAll()
        archiveService.clearChat(for: currentConversationDay)
        ensureWelcomeMessage()
    }

    func loadArchive(for date: Date) -> [LeafyMessage] {
        archiveService.loadChat(for: date)
    }

    private func ensureWelcomeMessage() {
        guard messages.isEmpty else { return }
        let welcome = LeafyMessage(
            text: makeIntroLine(),
            isUser: false
        )
        messages.append(welcome)
        persistToday()
    }

    private func persistToday() {
        archiveService.saveChat(for: currentConversationDay, messages: messages)
        archiveDates = archiveService.listArchivedDates()
    }

    private func makeIntroLine() -> String {
        LeafyContext.build(from: appState, recentMessages: []).introLine
    }

    private func fallbackLead(for error: Error) -> String {
        if let leafyError = error as? LeafyAIError {
            switch leafyError {
            case .temporarilyUnavailable:
                return "Leafy hängt gerade kurz, deshalb antworte ich dir erstmal direkt hier in der App."
            case .network:
                return "Ich komme gerade nicht ins Netz, deshalb antworte ich dir erstmal direkt hier in der App."
            case .missingAPIKey:
                return "Der Online-Chat ist gerade nicht eingerichtet, deshalb antworte ich dir erstmal direkt hier in der App."
            case .invalidResponse, .apiError:
                return "Der Online-Chat hat gerade nicht sauber geantwortet, deshalb antworte ich dir erstmal direkt hier in der App."
            }
        }

        return "Der Online-Chat hat gerade nicht sauber geantwortet, deshalb antworte ich dir erstmal direkt hier in der App."
    }
}
