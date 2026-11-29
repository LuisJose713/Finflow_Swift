import SwiftUI
import PhotosUI
import CoreTransferable
import ImageIO
import UniformTypeIdentifiers
import Vision

struct TransactionsView: View {
    @EnvironmentObject private var session: SessionStore
    @EnvironmentObject private var navigation: AppNavigationStore
    @State private var assistantDraft: AssistantTransactionDraft?
    @State private var receiptPhoto: PhotosPickerItem?
    @State private var isReadingReceipt = false
    @State private var transactions: [FinanceTransaction] = []
    @State private var categories: [FinanceCategory] = []
    @State private var accounts: [FinancialAccount] = []
    @State private var search = ""
    @State private var typeFilter = "all"
    @State private var selectedMonth = 0
    @State private var selectedYear = 0
    @State private var selectedCategory = 0
    @State private var error: String?
    @State private var isLoading = true
    @State private var refreshState = FinanceRefreshState()
    @State private var showingCreate = false
    @State private var editingTransaction: FinanceTransaction?
    @State private var deletingTransaction: FinanceTransaction?
    @State private var exportURL: URL?
    @State private var showingShare = false
    @State private var isExporting = false
    @State private var isVisible = false
    @State private var exportOperation = UUID()

    private var filtered: [FinanceTransaction] {
        transactions.filter { tx in
            (typeFilter == "all" || tx.type.lowercased() == typeFilter) && (search.isEmpty || tx.description.localizedCaseInsensitiveContains(search)) && (selectedMonth == 0 || Calendar.current.component(.month, from: tx.parsedDate) == selectedMonth) && (selectedYear == 0 || Calendar.current.component(.year, from: tx.parsedDate) == selectedYear) && (selectedCategory == 0 || tx.categoryId == selectedCategory)
        }.sorted { $0.parsedDate > $1.parsedDate }
    }
    var body: some View {
        NavigationStack {
            ScreenBackground {
                List {
                    Section {
                        PresentationCard(cardID: "transactions.intro", eyebrow: "Movimientos", title: "Cada movimiento cuenta.", detail: "Una visión clara de tus ingresos y gastos.", symbol: "arrow.left.arrow.right")
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    Section {
                        HStack {
                            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                            TextField("Buscar movimiento", text: $search)
                                .onChange(of: search) { _, value in search = String(value.prefix(120)) }
                        }
                        Picker("Tipo", selection: $typeFilter) {
                            Text("Todos").tag("all"); Text("Ingresos").tag("income"); Text("Gastos").tag("expense")
                        }.pickerStyle(.segmented)
                        Picker("Mes", selection: $selectedMonth) {
                            Text("Todos los meses").tag(0)
                            ForEach(1...12, id: \.self) { Text(Calendar.current.monthSymbols[$0 - 1]).tag($0) }
                        }
                        Picker("Año", selection: $selectedYear) {
                            Text("Todos los años").tag(0)
                            ForEach(yearOptions, id: \.self) { Text(String($0)).tag($0) }
                        }
                        if !categories.isEmpty {
                            Picker("Categoría", selection: $selectedCategory) {
                                Text("Todas las categorías").tag(0)
                                ForEach(categories) { Text($0.name).tag($0.id) }
                            }
                        }
                    }
                    .listRowBackground(FinFlowTheme.surface)
                    if isReadingReceipt {
                        ProgressView("Leyendo factura en el dispositivo…")
                            .frame(maxWidth: .infinity).padding()
                            .listRowBackground(Color.clear)
                    }
                    if let error { ErrorBanner(message: error).listRowBackground(Color.clear) }
                    if isExporting { ProgressView("Preparando archivo…").listRowBackground(Color.clear) }
                    if isLoading {
                        ProgressView("Cargando movimientos…").frame(maxWidth: .infinity).padding()
                            .listRowBackground(Color.clear)
                    } else if filtered.isEmpty {
                        EmptyState(icon: "arrow.left.arrow.right", title: "Sin movimientos", message: "Prueba otros filtros o agrega tu primera transacción.")
                            .listRowBackground(Color.clear)
                    } else {
                        ForEach(filtered) { tx in
                            Button { editingTransaction = tx } label: {
                                TransactionRow(transaction: tx).contentShape(Rectangle())
                            }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("transactions.edit.\(tx.id)")
                                .listRowBackground(FinFlowTheme.surface)
                                .swipeActions(allowsFullSwipe: false) {
                                    Button("Editar", systemImage: "pencil") { editingTransaction = tx }.tint(FinFlowTheme.accent)
                                    Button(role: .destructive) { deletingTransaction = tx } label: { Label("Eliminar", systemImage: "trash") }
                                }
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationTitle("Movimientos")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    PhotosPicker(selection: $receiptPhoto, matching: .images) {
                        Image(systemName: "doc.text.viewfinder")
                    }
                    .accessibilityLabel("Leer factura desde Fotos")
                    .disabled(isReadingReceipt || showingCreate)
                }
                ToolbarItem(placement: .topBarTrailing) { Menu { Button("Exportar PDF", systemImage: "doc.richtext") { Task { await export("pdf") } }; Button("Exportar Excel", systemImage: "tablecells") { Task { await export("xlsx") } }; Button("Exportar CSV", systemImage: "tablecells.badge.ellipsis") { Task { await export("csv") } } } label: { Image(systemName: "square.and.arrow.up") }.accessibilityLabel("Exportar movimientos").disabled(isExporting || showingShare) }
                ToolbarItem(placement: .topBarTrailing) { Button { showingCreate = true } label: { Image(systemName: "plus.circle.fill") }.accessibilityLabel("Nuevo movimiento").accessibilityIdentifier("transactions.add") }
            }
            .task { await load() }
            .financeLiveSync(enabled: !showingCreate && editingTransaction == nil && deletingTransaction == nil && !showingShare) { await load(silent: true) }
            .onReceive(NotificationCenter.default.publisher(for: .finflowFinanceChanged).receive(on: RunLoop.main)) { _ in
                Task { await load() }
            }
            .refreshable { await load() }
            .task(id: receiptPhoto) {
                if let receiptPhoto { await readReceipt(receiptPhoto) }
            }
            .sheet(isPresented: $showingCreate, onDismiss: {
                assistantDraft = nil
                Task { await load() }
            }) {
                CreateTransactionView(
                    categories: categories, accounts: accounts,
                    initialType: assistantDraft?.type ?? "expense",
                    assistantTitle: assistantDraft?.title,
                    assistantAmount: assistantDraft?.amount
                )
            }
            .sheet(item: $editingTransaction, onDismiss: { Task { await load() } }) { transaction in
                CreateTransactionView(categories: categories, accounts: accounts, editing: transaction)
            }
            .confirmationDialog("¿Eliminar este movimiento?", isPresented: Binding(
                get: { deletingTransaction != nil }, set: { if !$0 { deletingTransaction = nil } }
            ), titleVisibility: .visible) {
                Button("Eliminar definitivamente", role: .destructive) {
                    if let tx = deletingTransaction { Task { await delete(tx); deletingTransaction = nil } }
                }
                Button("Cancelar", role: .cancel) { deletingTransaction = nil }
            } message: { Text("Esta acción modifica tus datos financieros y no se puede deshacer.") }
            .sheet(isPresented: $showingShare, onDismiss: removeTemporaryExport) {
                if let exportURL { ShareSheet(items: [exportURL]) }
            }
            .onAppear {
                isVisible = true
                openAssistantDraftIfReady()
            }
            .onChange(of: navigation.pendingAssistantDraft) { _, _ in
                openAssistantDraftIfReady()
            }
            .onChange(of: isLoading) { _, loading in
                if !loading { openAssistantDraftIfReady() }
            }
            .onDisappear {
                isVisible = false
                exportOperation = UUID()
                isExporting = false
                if !showingShare { removeTemporaryExport() }
            }
        }
    }
    @MainActor
    private func openAssistantDraftIfReady() {
        guard isVisible, !isLoading, session.isAuthenticated, !showingCreate,
              let draft = navigation.takeAssistantDraft() else { return }
        assistantDraft = draft
        showingCreate = true
    }

    /// Vision runs on-device; only the proposed title and amount reach the
    /// existing authenticated movement form. No photo is uploaded or saved.
    @MainActor
    private func readReceipt(_ selection: PhotosPickerItem) async {
        guard isVisible, !isReadingReceipt, session.isAuthenticated,
              let userID = session.user?.id else { return }
        isReadingReceipt = true
        defer {
            receiptPhoto = nil
            isReadingReceipt = false
        }
        do {
            guard let receipt = try await selection.loadTransferable(type: ReceiptReading.self) else {
                throw ReceiptReading.ReadError.invalid
            }
            let recognized = receipt.draft
            guard !Task.isCancelled, isVisible, session.isAuthenticated, session.user?.id == userID,
                  !showingCreate else { return }
            assistantDraft = AssistantTransactionDraft(
                type: "expense", title: recognized.title, amount: recognized.amount
            )
            // The user MUST review the editable amount, category and account.
            // OCR never posts to /transactions.
            error = recognized.amount == nil
                ? "No identificamos el total de la factura. Complétalo y revisa el gasto antes de guardarlo."
                : nil
            showingCreate = true
        } catch {
            guard !Task.isCancelled, isVisible, session.isAuthenticated, session.user?.id == userID else { return }
            self.error = (error as? ReceiptReading.ReadError)?.errorDescription
                ?? "No pudimos reconocer la factura. Prueba con una foto nítida o registra el gasto manualmente."
        }
    }

    private var yearOptions: [Int] { Array(Set(transactions.map { Calendar.current.component(.year, from: $0.parsedDate) })).sorted(by: >) }
    @MainActor private func load(silent: Bool = false) async {
        guard let userID = session.user?.id,
              let request = refreshState.begin(silent: silent) else { return }
        if !silent { isLoading = true }
        defer { if refreshState.finish(request) { isLoading = false } }
        do {
            async let remote: [FinanceTransaction] = APIClient.shared.request("/transactions")
            async let cats: [FinanceCategory] = APIClient.shared.request("/categories")
            async let wallets: [FinancialAccount] = APIClient.shared.request("/accounts")
            let server = try await remote
            let loadedCategories = try await cats
            let loadedAccounts = (try? await wallets) ?? []
            guard !Task.isCancelled, refreshState.accepts(request), session.user?.id == userID else { return }
            categories = loadedCategories
            accounts = loadedAccounts
            transactions = server
            // Preserve old pending optimistic entries for explicit manual review;
            // never auto-post them after an ambiguous timeout.
            let legacyPending = OfflineTransactionStore.shared.cachedTransactions(userID: userID)
                .filter { $0.id < 0 }
            OfflineTransactionStore.shared.saveTransactions(legacyPending + server, userID: userID)
            self.error = OfflineTransactionStore.shared.hasPendingOperations(userID: userID)
                ? "Hay operaciones pendientes de una versión anterior. Por seguridad no se reenviarán automáticamente: comprueba los registros antes de introducirlos otra vez."
                : nil
        } catch {
            guard !Task.isCancelled, refreshState.accepts(request), session.user?.id == userID else { return }
            transactions = OfflineTransactionStore.shared.cachedTransactions(userID: userID)
                .filter { $0.id > 0 }
            self.error = transactions.isEmpty
                ? error.localizedDescription
                : "Sin conexión. Mostrando una copia cifrada de tus movimientos. Para registrar cambios debes conectarte."
        }
    }
    private func delete(_ tx: FinanceTransaction) async {
        let userID = Int(TokenStore.shared.read("userId") ?? "0") ?? 0
        do {
            try await APIClient.shared.perform("/transactions/\(tx.id)", method: "DELETE")
            OfflineTransactionStore.shared.removeFromCache(id: tx.id, userID: userID)
            transactions.removeAll { $0.id == tx.id }
        } catch {
            // Never report a deletion as complete when the server could not confirm it.
            self.error = "No se confirmó la eliminación. Comprueba tu conexión y vuelve a cargar los movimientos."
        }
    }
    private func removeTemporaryExport() {
        guard let exportURL else { return }
        try? FileManager.default.removeItem(at: exportURL)
        self.exportURL = nil
    }

    @MainActor private func export(_ kind: String) async {
        guard isVisible, !isExporting, !showingShare,
              let owner = TokenStore.shared.read("userId"),
              TokenStore.shared.read("token")?.isEmpty == false else { return }
        let operation = UUID()
        exportOperation = operation
        isExporting = true
        defer { if exportOperation == operation { isExporting = false } }
        do {
            var query: [String: String] = [:]
            if typeFilter != "all" { query["type"] = typeFilter }
            if selectedMonth != 0 { query["month"] = String(selectedMonth) }
            if selectedYear != 0 { query["year"] = String(selectedYear) }
            if selectedCategory != 0 { query["categoryId"] = String(selectedCategory) }
            if !search.isEmpty { query["search"] = search }
            let data = try await APIClient.shared.download("/transactions/export/\(kind)", query: query)
            // A download started before navigation or logout must not persist
            // the previous session's financial report after it completes.
            guard isVisible, exportOperation == operation,
                  TokenStore.shared.read("userId") == owner,
                  TokenStore.shared.read("token")?.isEmpty == false else { return }
            removeTemporaryExport()
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("transacciones_finflow_\(UUID().uuidString).\(kind)")
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            exportURL = url
            showingShare = true
        } catch {
            guard isVisible, exportOperation == operation,
                  TokenStore.shared.read("userId") == owner,
                  TokenStore.shared.read("token")?.isEmpty == false else { return }
            self.error = error.localizedDescription
        }
    }
}
struct EmptyResponse: Decodable {}

struct CreateTransactionView: View {
    @Environment(\.dismiss) private var dismiss
    let categories: [FinanceCategory]
    let accounts: [FinancialAccount]
    var editing: FinanceTransaction? = nil
    var initialType = "expense"
    var accountNotice: String? = nil
    var assistantTitle: String? = nil
    var assistantAmount: Double? = nil
    @State private var description = ""
    @State private var status = "completed"
    @State private var amount = ""
    @State private var type = "expense"
    @State private var categoryId = 0
    @State private var accountId = 0
    @State private var date = Date()
    @State private var isSaving = false
    @State private var error: String?
    private var suitableCategories: [FinanceCategory] { categories.filter { $0.type.lowercased() == (type == "income" ? "income" : "expense") } }
    var body: some View {
        NavigationStack {
            Form {
                if let accountNotice {
                    Section { Text(accountNotice).font(.footnote).foregroundStyle(.secondary) }
                }
                Section("Movimiento") {
                    Picker("Tipo", selection: Binding(
                        get: { type },
                        set: { newType in
                            guard newType != type else { return }
                            type = newType
                            categoryId = suitableCategories.first?.id ?? 0
                        }
                    )) {
                        Text("Gasto").tag("expense")
                        Text("Ingreso").tag("income")
                    }.pickerStyle(.segmented)
                    TextField("Título", text: $description)
                        .onChange(of: description) { _, value in description = String(value.prefix(255)) }
                    COPAmountField("Monto en COP", text: $amount)
                    Picker("Estado", selection: $status) {
                        Text("Realizado").tag("completed")
                        Text("Pendiente").tag("pending")
                        Text("Cancelado").tag("cancelled")
                    }
                    DatePicker("Fecha", selection: $date, displayedComponents: .date)
                    if !suitableCategories.isEmpty {
                        Picker("Categoría", selection: $categoryId) {
                            ForEach(suitableCategories) { Text($0.name).tag($0.id) }
                        }
                        .accessibilityIdentifier("transaction.category")
                    }
                    if !accounts.filter({ !$0.archived }).isEmpty { Picker("Billetera", selection: $accountId) { Text("Sin billetera").tag(0); ForEach(accounts.filter { !$0.archived }) { Text($0.name).tag($0.id) } } }
                }
                if let error { Section { Text(error).foregroundStyle(.red) } }
                Section { Button { Task { await save() } } label: { if isSaving { ProgressView() } else { Text(editing == nil ? "Guardar movimiento" : "Guardar cambios").frame(maxWidth: .infinity) } }.disabled(isSaving) }
            }
            .scrollContentBackground(.hidden).background(FinFlowTheme.background)
            .navigationTitle(editing == nil ? "Nuevo movimiento" : "Editar movimiento").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarLeading) { Button("Cancelar") { dismiss() }.disabled(isSaving) } }
            .interactiveDismissDisabled(isSaving)
            .modifier(FinFlowKeyboardDismiss())
            .onAppear {
                if let editing {
                    description = editing.description
                    status = editing.status ?? "completed"
                    amount = String(editing.amount)
                    type = editing.type.lowercased()
                    categoryId = editing.categoryId
                    accountId = editing.accountId ?? 0
                    date = editing.parsedDate
                } else if categoryId == 0 {
                    type = initialType == "income" ? "income" : "expense"
                    categoryId = suitableCategories.first?.id ?? 0
                    if let assistantTitle, !assistantTitle.isEmpty { description = assistantTitle }
                    if let assistantAmount, assistantAmount.isFinite, assistantAmount > 0 {
                        amount = String(assistantAmount)
                    }
                }
            }
        }
    }
    @MainActor private func save() async {
        guard !isSaving else { return }
        guard !description.trimmingCharacters(in: .whitespaces).isEmpty, suitableCategories.contains(where: { $0.id == categoryId }), let value = Double(amount.replacingOccurrences(of: ",", with: ".")), value.isFinite, value > 0 else { error = "Ingresa un título y un monto válido."; return }
        isSaving = true; defer { isSaving = false }
        var dto = CreateTransactionRequest(description: description, amount: value, type: type, categoryId: categoryId, date: DateFormatters.isoDay.string(from: date), notes: nil)
        dto.accountId = accountId == 0 ? nil : accountId
        dto.status = status
        do {
            let path = editing.map { "/transactions/\($0.id)" } ?? "/transactions"
            let method = editing == nil ? "POST" : "PUT"
            let _: FinanceTransaction = try await APIClient.shared.request(path, method: method, body: dto)
            dismiss()
        } catch {
            self.error = OfflineTransactionStore.isConnectivityError(error)
                ? "No pudimos confirmar si el movimiento llegó al servidor. No se reintentará automáticamente para evitar duplicados. Comprueba la lista cuando vuelva Internet."
                : error.localizedDescription
        }
    }
}


/// Offline OCR for a selected receipt image. Heuristics never authorize a write.
struct ReceiptReading: Transferable {
    let draft: ReceiptTextParser.Draft

    enum ReadError: LocalizedError {
        case tooLarge, invalid
        var errorDescription: String? {
            switch self {
            case .tooLarge: return "La factura es demasiado grande. Elige una foto de hasta 10 MiB o recórtala."
            case .invalid: return "No pudimos leer la factura. Elige una foto nítida."
            }
        }
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            // The picker owns this file. Complete all reads before this closure returns.
            try Task.checkCancellation()
            let image = try thumbnail(at: received.file)
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["es-ES", "en-US"]
            request.usesLanguageCorrection = true
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            try Task.checkCancellation()
            let observations = request.results ?? []
            guard observations.count <= ReceiptTextParser.maxLines,
                  let draft = ReceiptTextParser.parse(observations.compactMap { $0.topCandidates(1).first?.string })
            else { throw ReadError.invalid }
            return ReceiptReading(draft: draft)
        }
    }

    static func thumbnail(at url: URL) throws -> CGImage {
        let file = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard file.isRegularFile == true, let size = file.fileSize, size > 0 else { throw ReadError.invalid }
        guard size <= 10 * 1024 * 1024 else { throw ReadError.tooLarge }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source), UTType(type as String)?.conforms(to: .image) == true,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0 else {
            throw ReadError.invalid
        }
        guard width <= 32_768, height <= 32_768, width <= 100_000_000 / height else { throw ReadError.tooLarge }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048, kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw ReadError.invalid
        }
        return image
    }
}

enum ReceiptTextParser {
    static let maxLines = 512
    struct Draft: Sendable {
        let title: String
        let amount: Double?
    }

    static func parse(_ recognizedLines: [String]) -> Draft? {
        guard recognizedLines.count <= maxLines, recognizedLines.allSatisfy({ $0.utf8.count <= 1024 }) else { return nil }
        let lines = recognizedLines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return nil }
        let title = lines.prefix(8).first { text in
            let normalized = normalize(text)
            return normalized.rangeOfCharacter(from: .letters) != nil &&
                !["factura", "nit", "fecha", "telefono", "documento", "cliente",
                  "subtotal", "total", "cajero"].contains(where: normalized.contains)
        }.map { String($0.prefix(80)) } ?? "Compra de factura"

        let normalized = lines.map(normalize)
        let payableLabel = #/(?:(?:(?:valor|importe|saldo)\s+)?(?:total\s+)?a\s+pagar|total\s+(?:de\s+la\s+)?factura)\b(.*)/#
        let totalLabel = #/(?:(?:gran|importe|valor)\s+)?total\b(.*)/#
        let payable = normalized.compactMap { $0.wholeMatch(of: payableLabel)?.output.1 }
        let totals = payable.isEmpty ? normalized.compactMap { $0.wholeMatch(of: totalLabel)?.output.1 } : payable
        let money = #/\s*[:=]?\s*(?:cop\s*)?\$?\s*([0-9]+(?:[.,][0-9]+)*)(?:\s+cop)?\s*/#
        let amounts = Set(totals.compactMap { suffix -> Double? in
            guard let token = suffix.wholeMatch(of: money)?.output.1 else { return nil }
            return amount(from: token)
        })
        // Leave the amount blank when several plausible totals disagree.
        return Draft(title: title, amount: amounts.count == 1 ? amounts.first : nil)
    }

    private static func normalize(_ line: String) -> String {
        line.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "es_CO"))
            .lowercased()
    }

    private static func amount(from token: Substring) -> Double? {
        let normalized: String
        if token.wholeMatch(of: #/[0-9]+(?:[.,][0-9]{1,2})?/#) != nil {
            normalized = token.replacingOccurrences(of: ",", with: ".")
        } else if token.wholeMatch(of: #/[0-9]{1,3}(?:\.[0-9]{3})+(?:,[0-9]{1,2})?/#) != nil {
            normalized = token.replacingOccurrences(of: ".", with: "").replacingOccurrences(of: ",", with: ".")
        } else if token.wholeMatch(of: #/[0-9]{1,3}(?:,[0-9]{3})+(?:\.[0-9]{1,2})?/#) != nil {
            normalized = token.replacingOccurrences(of: ",", with: "")
        } else {
            return nil
        }
        guard let amount = Double(normalized), amount > 0, amount <= 1_000_000_000_000 else { return nil }
        return amount
    }
}
