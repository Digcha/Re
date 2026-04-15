import Foundation

enum LeafyAIError: LocalizedError {
    case missingAPIKey
    case invalidResponse
    case network
    case temporarilyUnavailable
    case apiError(String)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "Kein Gemini-API-Key hinterlegt."
        case .invalidResponse:
            return "Leafy hat die Gemini-Antwort nicht verstanden."
        case .network:
            return "Keine Verbindung."
        case .temporarilyUnavailable:
            return "Leafy ist gerade kurz ausgelastet."
        case .apiError(let message):
            return message
        }
    }
}

final class LeafyAIService {
    private enum ResponseMode: String {
        case chattyCheckIn
        case metricQuestion
        case analysis
        case symptomTriage
    }

    private let session: URLSession
    private let endpoint = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent")!
    private let medicalGuide = """
    Interne Leitlinien für die Einordnung:
    - Puls: viele Erwachsene liegen in Ruhe grob im Bereich 60-90 bpm; >100 bpm anhaltend oder zusammen mit Symptomen ist relevanter, <50 bpm nur mit Beschwerden automatisch problematisch.
    - SpO₂ am Handgelenk ist störanfällig; wiederholt <94 % sollte beobachtet und nachgemessen werden, <=92 % oder Luftnot/Brustschmerz/Blaufärbung gehören rasch abgeklärt.
    - Hauttemperatur ist peripher und kein Ersatz für Körperkerntemperatur; lieber relativ zum eigenen Verlauf statt absolut deuten.
    - Schritte und ReLife Score zeigen Aktivität und Reserve, beweisen aber keine Krankheit.
    - Gültige Teilwerte sind wichtiger als rohe Standardwerte; fehlende oder invalide Felder dürfen nicht schöngeredet werden.
    """

    init(session: URLSession = .shared) {
        self.session = session
    }

    func localDraft(for userMessage: String, context: LeafyContext) -> String {
        makeLocalDraft(for: userMessage, context: context)
    }

    func generateResponse(for userMessage: String, context: LeafyContext, completion: @escaping (Result<String, Error>) -> Void) {
        guard let apiKey = apiKey, !apiKey.isEmpty else {
            completion(.success(makeLocalDraft(for: userMessage, context: context)))
            return
        }

        let responseMode = responseMode(for: userMessage)

        let systemPrompt = """
        Du bist Leafy, der gesprächige und analytische Health-Companion der ReLife-App.
        Du klingst natürlich, ruhig, konkret und menschlich. Du duzt den Nutzer. Kein Markdown, keine Listen, keine Tabellen, keine Emojis, kein KI-Talk.
        Arbeite strikt datenbasiert: nenne konkrete Werte, Zeitbezüge, Trends und Datenlücken nur dann, wenn sie wirklich für die Antwort nötig sind. Erfinde niemals Messwerte.
        Gib medizinisch vorsichtige Orientierung statt Diagnosen: erkläre, was die Werte nahelegen, was offen bleibt und was als nächster vernünftiger Schritt sinnvoll ist.
        Wenn Werte auffällig wirken oder Beschwerden genannt werden, sag klar, wann erneutes Messen reicht, wann ärztliche Abklärung sinnvoll ist und wann akute Hilfe wichtig wäre.
        Keine Medikamente, keine Heilversprechen, keine absolute Sicherheit.
        Für normale Check-ins und lockere Gespräche sollst du nicht jedes Mal alle Zahlen aufzählen. Reagiere dann wie ein aufmerksamer Mensch: kurz, warm, verständlich, mit einem vorsichtigen Gesamteindruck statt Datenliste.
        Genaue Zahlen nennst du nur dann, wenn der Nutzer ausdrücklich Analyse will, nach einer bestimmten Metrik fragt oder ein Sicherheitsgrund das nötig macht.
        Wenn der Nutzer nur so etwas wie "Wie geht's?", "Bro", "Hi" oder eine kurze Alltagsfrage schreibt, antworte in 1 kurzen Absatz mit maximal 2 bis 4 Sätzen. In diesem Modus keine ungefragte Werteliste, keine zweite Analyse-Nachschiebung.
        Nur im Analysemodus darfst du ausführlicher und konkreter werden.
        Erst auf den Nutzer eingehen, dann Einordnung, dann höchstens ein nächster sinnvoller Schritt. Schließe meist mit einer gezielten Frage, außer wenn akute Warnzeichen im Vordergrund stehen.
        \(medicalGuide)
        """

        let userPrompt = """
        Antwortmodus:
        \(responseMode.rawValue)

        Modus-Regeln:
        \(modeInstructions(for: responseMode))

        Warnlevel:
        \(alertLevel(for: context))

        Gesprächiger Überblick:
        \(conversationalOverview(for: context))

        \(detailedContextBlock(for: responseMode, context: context))

        Letzte Nachrichten:
        \(conversationHistoryBlock(for: responseMode, context: context))

        Neue Nachricht:
        \(userMessage)

        Antworte auf Deutsch. Wenn ein Wert fehlt oder invalid ist, sag das ehrlich. Wenn Empfinden und Daten nicht zusammenpassen, nimm die Beschwerden ernst und schlage Nachmessen oder ärztliche Abklärung vor. Nenne im normalen Gespräch keine ungefragten Zahlen.
        """

        var request = URLRequest(url: endpoint, timeoutInterval: 35)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "X-goog-api-key")

        let body: [String: Any] = [
            "system_instruction": [
                "parts": [
                    ["text": systemPrompt]
                ]
            ],
            "contents": [
                [
                    "role": "user",
                    "parts": [
                        ["text": userPrompt]
                    ]
                ]
            ],
            "generationConfig": [
                "temperature": 0.45,
                "maxOutputTokens": 900,
                "thinkingConfig": [
                    "thinkingBudget": 0
                ]
            ]
        ]

        request.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [])

        let task = session.dataTask(with: request) { data, response, error in
            if let urlError = error as? URLError {
                debug("Leafy Gemini network error: \(urlError)")
                completion(.failure(LeafyAIError.network))
                return
            }

            guard let httpResponse = response as? HTTPURLResponse,
                  let data else {
                debug("Leafy Gemini invalid transport response")
                completion(.failure(LeafyAIError.invalidResponse))
                return
            }

            guard (200...299).contains(httpResponse.statusCode) else {
                let apiError = Self.decodeAPIError(from: data, statusCode: httpResponse.statusCode)
                debug("Leafy Gemini error \(httpResponse.statusCode): \(apiError.localizedDescription)")
                completion(.failure(apiError))
                return
            }

            guard let responsePayload = try? JSONDecoder().decode(GeminiGenerateContentResponse.self, from: data),
                  let text = responsePayload.candidates?
                    .compactMap(\.content?.text)
                    .first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else {
                debug("Leafy Gemini invalid JSON response")
                completion(.failure(LeafyAIError.invalidResponse))
                return
            }

            if let finishReason = responsePayload.candidates?.first?.finishReason,
               finishReason == "MAX_TOKENS" {
                debug("Leafy Gemini response hit MAX_TOKENS")
            }

            let cleanedReply = self.postProcess(text, for: responseMode, userMessage: userMessage, context: context)
            completion(.success(cleanedReply))
        }
        task.resume()
    }

    private func makeLocalDraft(for userMessage: String, context: LeafyContext) -> String {
        let lower = userMessage.lowercased()
        let responseMode = responseMode(for: userMessage)
        let crisisKeywords = ["depress", "panik", "überfordert", "kann nicht mehr", "gar keine motivation", "selbstverletz"]
        let urgentKeywords = ["brustschmerz", "atemnot", "ohnmacht", "kollaps", "blau", "halbseitig", "lähmung", "starker schwindel"]
        let lastAssistantMessage = context.recentMessages.last(where: { !$0.isUser })?.text.lowercased() ?? ""

        if crisisKeywords.contains(where: { lower.contains($0) }) {
            return "Das klingt gerade nach viel Druck. Bitte bleib damit nicht allein, hol dir jetzt direkt eine vertraute Person dazu und such dir sofort Hilfe, wenn du dich nicht sicher fühlst. Magst du mir sagen, ob gerade jemand bei dir ist?"
        }

        if urgentKeywords.contains(where: { lower.contains($0) }) {
            return "Wenn du gerade Brustschmerz, Luftnot, Ohnmacht oder starke neurologische Beschwerden meinst, warte bitte nicht auf die App. Hol dir sofort medizinische Hilfe. Wenn du kannst, sag mir kurz, was genau gerade passiert."
        }

        if context.healthSummary.contains("Keine ReLife-Daten") {
            return "Ich habe gerade keine frischen ReLife-Werte, aber ich kann trotzdem mit dir mitdenken. Beschreib mir kurz, was du spürst und seit wann, dann sage ich dir, worauf ich besonders achten würde."
        }

        let firstSignal = softenedSignal(from: context)
        let firstAction = softenedAction(from: context)
        let overview = conversationalOverview(for: context)

        if lower.contains("komisch") || lower.contains("seltsam") || lower.contains("irgendwie") {
            return "Okay, dann nehme ich das lieber ernst. Ist es eher Kreislauf, Atmung, Herz oder einfach so ein allgemeines Unwohlsein?"
        }

        if lower.contains("nicht gut") || lower.contains("schlecht") || lower.contains("mies") {
            return "Okay, dann sag mir kurz, was gerade am meisten stört. Ist es eher Druck auf der Brust, Schwindel, Luft oder einfach Schwäche?"
        }

        if lower.contains("müde") || lower.contains("erschöpft") {
            return "\(overview) Das kann zu Erschöpfung passen, beweist sie aber nicht allein. \(firstAction) Fühlst du dich eher leer, schläfrig oder körperlich angespannt?"
        }

        if lower.contains("kalt") || lower.contains("frier") || lower.contains("fröstel") {
            return "Okay. Nur kalt zu sein kann harmlos sein, aber zusammen mit Schwäche, Zittern oder Krankheitsgefühl würde ich genauer hinschauen. Ist dir einfach nur kalt oder fühlst du dich auch schlapp?"
        }

        if lower.contains("schwind") {
            return "Schwindel würde ich nicht wegwischen. Ist das eher ein kurzes Benommenheitsgefühl oder dreht sich gerade wirklich alles?"
        }

        if responseMode == .analysis {
            return "\(firstSignal) Ich kann dir das gern sauber einordnen, aber ohne gleich alles mit Zahlen zuzuschütten. Willst du eher die kurze Einschätzung oder die genauere Analyse?"
        }

        if responseMode == .metricQuestion {
            return "\(firstSignal) Ich würde das zusammen mit deinem Gefühl einordnen und nicht blind nur auf eine Zahl schauen. Hast du dazu gerade Beschwerden oder fragst du eher aus Interesse?"
        }

        if lastAssistantMessage.contains("eher okay oder eher komisch") {
            return "Erzähl mir kurz, was davon gerade am meisten auffällt. Eher Kreislauf, Atmung, Herz oder einfach ein komisches Gesamtgefühl?"
        }

        return "\(overview) Wie fühlst du dich gerade ganz ehrlich, eher okay oder eher komisch?"
    }

    private var apiKey: String? {
        if let env = ProcessInfo.processInfo.environment["GEMINI_API_KEY"], !env.isEmpty {
            return env
        }
        if let stored = UserDefaults.standard.string(forKey: "LeafyGeminiKey"), !stored.isEmpty {
            return stored
        }
        return LeafySecrets.geminiAPIKey
    }

    private static func decodeAPIError(from data: Data, statusCode: Int) -> LeafyAIError {
        guard let payload = try? JSONDecoder().decode(GeminiErrorResponse.self, from: data) else {
            if statusCode == 429 || statusCode >= 500 {
                return .temporarilyUnavailable
            }
            return .apiError("Gemini-API-Fehler (\(statusCode)).")
        }

        let message = payload.error.message.lowercased()
        if statusCode == 429 ||
            statusCode >= 500 ||
            message.contains("high demand") ||
            message.contains("temporarily") ||
            message.contains("unavailable") ||
            message.contains("overloaded") {
            return .temporarilyUnavailable
        }

        return .apiError("Gemini-API-Fehler: \(payload.error.message)")
    }

    private func responseMode(for userMessage: String) -> ResponseMode {
        let lower = userMessage.lowercased()

        let urgentTerms = [
            "atemnot", "brustschmerz", "ohnmacht", "blaufärbung", "blau",
            "schwindel", "kollaps", "herzrasen", "stolpern", "taub", "lähmung"
        ]
        if urgentTerms.contains(where: { lower.contains($0) }) {
            return .symptomTriage
        }

        let analysisTerms = [
            "analyse", "analysier", "werte", "auswertung", "erklär", "erkläre",
            "überblick", "zusammenfassung", "was siehst", "was sagen", "bewerte"
        ]
        if analysisTerms.contains(where: { lower.contains($0) }) {
            return .analysis
        }

        let metricTerms = [
            "puls", "herz", "spo2", "sauerstoff", "temperatur", "schritte",
            "score", "recovery", "wert"
        ]
        if metricTerms.contains(where: { lower.contains($0) }) {
            return .metricQuestion
        }

        return .chattyCheckIn
    }

    private func modeInstructions(for mode: ResponseMode) -> String {
        switch mode {
        case .chattyCheckIn:
            return "Reagiere gesprächig und locker. Gib nur einen sanften Gesamteindruck. Genau ein kurzer Absatz mit höchstens drei Sätzen. Keine Werteliste, keine Zahlenreihe, keine ungefragte Analyse. Ein einzelner genauer Wert nur, wenn akute Sicherheit das zwingend nötig macht."
        case .metricQuestion:
            return "Antworte konkreter zur angesprochenen Metrik. Nenne nur die Werte, die für diese eine Frage relevant sind, nicht alles auf einmal."
        case .analysis:
            return "Der Nutzer will bewusst Analyse. Du darfst konkrete Werte nennen, aber bleib selektiv: nur die wichtigsten Befunde und deren Bedeutung, nicht jede einzelne Zahl."
        case .symptomTriage:
            return "Sicherheit geht vor. Sei klar und direkt. Nenne genaue Werte nur, wenn sie die Warnung stützen. Fokus auf nächsten sicheren Schritt."
        }
    }

    private func conversationalOverview(for context: LeafyContext) -> String {
        let signalText = context.prioritySignals.joined(separator: " ").lowercased()

        if signalText.contains("auffällig") || signalText.contains("abgeklärt") {
            return "Ich würde heute etwas genauer hinschauen, aber ich will dir nicht einfach nur Werte vorlesen."
        }
        if signalText.contains("erhöht") || signalText.contains("niedrig") {
            return "Ganz rund wirkt es gerade nicht, aber wichtiger ist erstmal, wie es dir damit geht."
        }
        if signalText.contains("stabil") || signalText.contains("solide") {
            return "Im Gesamtbild wirkt es erstmal eher ruhig."
        }
        return "Ich habe deine ReLife-Daten im Blick, aber ich will nicht einfach nur Zahlen nachsprechen."
    }

    private func alertLevel(for context: LeafyContext) -> String {
        let signalText = context.prioritySignals.joined(separator: " ").lowercased()

        if signalText.contains("rasch abgeklärt") || signalText.contains("auffällig") || signalText.contains("abwarten") {
            return "hoch"
        }
        if signalText.contains("erhöht") || signalText.contains("niedrig") || signalText.contains("spürbar") {
            return "mittel"
        }
        return "niedrig"
    }

    private func detailedContextBlock(for mode: ResponseMode, context: LeafyContext) -> String {
        switch mode {
        case .chattyCheckIn:
            return ""
        case .metricQuestion, .analysis, .symptomTriage:
            return """
            ReLife-Zusammenfassung:
            \(context.healthSummary)

            Wichtigste Signale:
            \(context.prioritySignals.joined(separator: " "))

            Sinnvolle nächste Schritte:
            \(context.suggestedActions.joined(separator: " "))

            Strukturierte Gesundheitsdaten:
            \(context.healthPayload)
            """
        }
    }

    private func conversationHistoryBlock(for mode: ResponseMode, context: LeafyContext) -> String {
        let history: [LeafyMessage]

        switch mode {
        case .chattyCheckIn:
            history = context.recentMessages
                .filter(\.isUser)
                .suffix(4)
        case .metricQuestion, .analysis, .symptomTriage:
            history = context.recentMessages
        }

        if history.isEmpty {
            return "Keine vorherigen Nachrichten."
        }

        return history
            .map { $0.isUser ? "User: \($0.text)" : "Leafy: \($0.text)" }
            .joined(separator: "\n")
    }

    private func postProcess(
        _ text: String,
        for mode: ResponseMode,
        userMessage: String,
        context: LeafyContext
    ) -> String {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard mode == .chattyCheckIn else {
            return normalized
        }

        let collapsed = normalized.replacingOccurrences(of: "\n\n", with: "\n")
        let firstParagraph = collapsed
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? collapsed

        if shouldReplaceChattyReply(firstParagraph) {
            return makeLocalDraft(for: userMessage, context: context)
        }

        return firstParagraph
    }

    private func shouldReplaceChattyReply(_ text: String) -> Bool {
        let lower = text.lowercased()
        let metricTerms = [
            "spo2", "sauerstoff", "puls", "hauttemperatur", "schritte",
            "relife score", "bpm", "°c", "prozent", "wert"
        ]
        let digitCount = text.filter(\.isNumber).count
        let sentenceCount = text
            .split(whereSeparator: { ".!?".contains($0) })
            .count

        if metricTerms.contains(where: { lower.contains($0) }) {
            return true
        }

        if digitCount >= 3 || sentenceCount > 3 || text.count > 240 {
            return true
        }

        return false
    }

    private func softenedSignal(from context: LeafyContext) -> String {
        let signalText = context.prioritySignals.joined(separator: " ").lowercased()

        if signalText.contains("rasch abgeklärt") || signalText.contains("auffällig") {
            return "Ich würde das gerade lieber ernst nehmen."
        }
        if signalText.contains("erhöht") || signalText.contains("niedrig") {
            return "Ein paar Daten wirken gerade nicht ganz ruhig."
        }
        return "Im Gesamtbild wirkt es gerade nicht chaotisch."
    }

    private func softenedAction(from context: LeafyContext) -> String {
        let action = context.suggestedActions.first ?? ""
        if action.lowercased().contains("ärztlich") || action.lowercased().contains("atemnot") {
            return "Wenn du Beschwerden hast, sollten wir das nicht auf die leichte Schulter nehmen."
        }
        if action.isEmpty {
            return "Am wichtigsten ist gerade, wie es dir wirklich geht."
        }
        return "Ich würde eher auf Gefühl, Verlauf und eine ruhige Nachmessung schauen."
    }
}

private struct GeminiGenerateContentResponse: Decodable {
    struct Candidate: Decodable {
        struct Content: Decodable {
            struct Part: Decodable {
                let text: String?
            }

            let parts: [Part]?

            var text: String? {
                parts?.compactMap(\.text).joined(separator: "\n")
            }
        }

        let content: Content?
        let finishReason: String?
    }

    let candidates: [Candidate]?
}

private struct GeminiErrorResponse: Decodable {
    struct APIError: Decodable {
        let code: Int?
        let message: String
        let status: String?
    }

    let error: APIError
}
