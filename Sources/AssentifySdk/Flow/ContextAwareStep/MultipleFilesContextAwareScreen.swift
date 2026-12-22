import SwiftUI
import Foundation
import PDFKit
import UIKit

// MARK: - Enums / models (public API unchanged)

enum OtpChannelEnum: Int, Codable {
    case sms = 1
    case whatsapp = 2
    case both = 3
    case email = 4

    var name: String {
        switch self {
        case .sms: return "Sms"
        case .whatsapp: return "Whatsapp"
        case .both: return "Both"
        case .email: return "Email"
        }
    }

    static func from(value: Int) -> OtpChannelEnum? {
        return OtpChannelEnum(rawValue: value)
    }
}

public enum ContextAwareStepEventType: String {
    case onSend
    case onTokensComplete
    case onSignature
    case onError
}

public struct SelectedTemplatesTokens: Codable {
    public let templateId: Int
    public let templateName: String
    public let documentTokens: [TokensMappings]

    public init(templateId: Int, templateName: String, documentTokens: [TokensMappings]) {
        self.templateId = templateId
        self.templateName = templateName
        self.documentTokens = documentTokens
    }
}

public struct DocumentWithTokensModel: Codable {
    public let templateId: Int
    public let createUserDocumentResponseModel: CreateUserDocumentResponseModel

    public init(templateId: Int, createUserDocumentResponseModel: CreateUserDocumentResponseModel) {
        self.templateId = templateId
        self.createUserDocumentResponseModel = createUserDocumentResponseModel
    }
}

public struct DocumentWithTokensAndSinged: Codable {
    public let templateId: Int
    public let signatureResponseModel: SignatureResponseModel

    public init(templateId: Int, signatureResponseModel: SignatureResponseModel) {
        self.templateId = templateId
        self.signatureResponseModel = signatureResponseModel
    }
}

/// Review state of one document: notOpened → opened (viewer shown) → reviewed (scrolled to the end).
fileprivate enum DocumentReviewStatus { case notOpened, opened, reviewed }

fileprivate enum SigningScreen: Equatable {
    case documents
    case review(templateId: Int)
    case consent
    case viewSigned(templateId: Int)
}

// MARK: - Strings
// Mirrors Android's flowStrings().signing.*. Move these into FlowStrings for localization.
fileprivate enum SigningStrings {
    static let documentsToSign = "Documents to sign"
    static let reviewAndSignDocument = "Review the document, then sign it."
    static func signDocumentsOnce(_ n: Int) -> String { "Review all \(n) documents, then sign them once." }

    static let statusNotOpened = "Not opened"
    static let statusOpened = "Opened"
    static let statusReviewed = "Reviewed"
    static let statusSigned = "Signed"

    static func pagesCount(_ n: Int) -> String { "\(n) pages" }
    static func documentXOfY(_ x: Int, _ y: Int) -> String { "Document \(x) of \(y)" }
    static func pageXOfY(_ x: Int, _ y: Int) -> String { "Page \(x) of \(y)" }

    static let reviewDocumentToContinue = "Scroll to the end of the document to continue."
    static func reviewAllToContinue(_ n: Int) -> String { "Review all \(n) documents to continue." }

    static let signDocument = "Sign document"
    static let signAllDocuments = "Sign all documents"
    static func signNDocuments(_ n: Int) -> String { "Sign \(n) documents" }
    static let backToDocuments = "Back to documents"

    static let consentAndSign = "Consent and sign"
    static let coversDocument = "Your signature will be applied to this document."
    static func coversAllDocuments(_ n: Int) -> String { "One signature will be applied to all \(n) documents." }

    static let documentSigned = "Document signed"
    static func documentsSigned(_ n: Int) -> String { "\(n) documents signed" }
    static let documentSealed = "Your document has been signed and sealed."
    static let eachSealedSeparately = "Each document has been signed and sealed separately."

    static let view = "View"
    static let download = "Download"
    static let downloadAll = "Download all"
    static let retry = "Retry"
}

fileprivate struct ShareFile: Identifiable {
    let id = UUID()
    let urls: [URL]
    init(url: URL) { self.urls = [url] }
    init(urls: [URL]) { self.urls = urls }
}

// MARK: - View model (same role as Android's Activity: owns state + SDK callbacks)

fileprivate final class MultipleFilesContextAwareViewModel: ObservableObject, ContextAwareDelegate {

    @Published var eventType: ContextAwareStepEventType = .onSend
    @Published var contextAwareSigningObject: ContextAwareSigningModel? = nil
    @Published var confirmationCleaned: String = ""
    @Published var clickLoading: Bool = false
    @Published var errorMessage: String? = nil

    @Published var selectedTemplates: [SelectedTemplatesTokens] = []
    @Published var documentWithTokensObject: [DocumentWithTokensModel] = []
    @Published var documentWithTokensAndSigned: [DocumentWithTokensAndSinged] = []
    @Published var documentStatus: [Int: DocumentReviewStatus] = [:]
    @Published var documentPageCounts: [Int: Int] = [:]

    @Published var checked: Bool = false
    @Published var shareFile: ShareFile? = nil

    let defaultTitle: String
    private let flowController: FlowController
    private let timeStarted: String = getCurrentDateTimeForTracking()

    private var contextAwareSigning: ContextAwareSigning? = nil
    private var didStart = false
    private var currentTemplateId: Int? = nil

    /// Documents sent for signing that are still waiting for a response (FIFO).
    private var approvedDocuments: [DocumentWithTokensModel] = []
    private var signaturesInFlight = 0
    private var pendingAutoDownloads: [Int] = []

    init(flowController: FlowController) {
        self.flowController = flowController

        var title = ""
        if let step = flowController.getCurrentStep(), let def = step.stepDefinition {
            flowController.trackProgress(
                currentStep: step,
                inputData: flowController.outputPropertiesToMap(def.outputProperties),
                response: nil,
                status: "InProgress"
            )
            title = ConfigModelObject.shared.get()?
                .stepDefinitions
                .first(where: { $0.stepId == def.stepId })?
                .customization.header ?? ""
        }
        self.defaultTitle = title
    }

    func start() {
        guard !didStart else { return }
        didStart = true
        let stepId = flowController.getCurrentStep()?.stepDefinition?.stepId
        contextAwareSigning = AssentifySdkObject.shared.get()?.startContextAwareSigning(
            contextAwareDelegate: self,
            stepId: stepId
        )
    }

    // MARK: Lookups

    func document(for templateId: Int) -> CreateUserDocumentResponseModel? {
        documentWithTokensObject.first(where: { $0.templateId == templateId })?.createUserDocumentResponseModel
    }

    func signed(for templateId: Int) -> DocumentWithTokensAndSinged? {
        documentWithTokensAndSigned.first(where: { $0.templateId == templateId })
    }

    func status(of templateId: Int) -> DocumentReviewStatus {
        documentStatus[templateId] ?? .notOpened
    }

    private func totalDocuments() -> Int {
        contextAwareSigningObject?.data.selectedTemplates.count ?? selectedTemplates.count
    }

    // MARK: Review state

    func markOpened(_ templateId: Int) {
        if documentStatus[templateId] != .reviewed { documentStatus[templateId] = .opened }
    }

    func markReviewed(_ templateId: Int) {
        if documentStatus[templateId] != .reviewed { documentStatus[templateId] = .reviewed }
    }

    func setPageCount(_ templateId: Int, _ pages: Int) {
        if documentPageCounts[templateId] != pages { documentPageCounts[templateId] = pages }
    }

    func dismissError() { errorMessage = nil }

    // MARK: Actions

    /// Fill the tokens and create the document instance (only once per template).
    func openDocument(_ template: SelectedTemplatesTokens) {
        if documentWithTokensObject.contains(where: { $0.templateId == template.templateId }) { return }
        if clickLoading { return }
        errorMessage = nil
        clickLoading = true

        var tokenValues: [String: String] = [:]
        for token in template.documentTokens {
            tokenValues[String(token.tokenId)] = getValueByKey(token.sourceKey)
        }
        currentTemplateId = template.templateId
        contextAwareSigning?.createUserDocumentInstance(templateId: template.templateId, data: tokenValues)
    }

    /// One signature (and one OTP, if enabled) sent for every unsigned document in parallel.
    func signAll(signature: String, verifyOtpRequestOtpModel: VerifyOtpRequestOtpModel?) {
        guard let data = contextAwareSigningObject?.data else { return }
        let toSign = documentWithTokensObject.filter { doc in
            !documentWithTokensAndSigned.contains(where: { $0.templateId == doc.templateId })
        }
        guard !toSign.isEmpty else { return }

        errorMessage = nil
        clickLoading = true
        approvedDocuments = toSign
        signaturesInFlight = toSign.count

        let signerName = getValuesByKeys(data.autoGeneratedSignatureValues ?? [])
        let faceImage = getFaceImage(key: data.faceImageSource ?? "")

        for doc in toSign {
            contextAwareSigning?.signature(
                documentId: doc.createUserDocumentResponseModel.documentId,
                documentInstanceId: doc.createUserDocumentResponseModel.templateInstanceId,
                signature: signature,
                verifyOtpRequestOtpModel: verifyOtpRequestOtpModel,
                signerName: signerName,
                enableSignatureVisualVerifier: data.enableSignatureVisualVerifier,
                faceImage: faceImage
            )
        }
    }

    func downloadAll() {
        downloadAndShare(templateIds: documentWithTokensAndSigned.map { $0.templateId })
    }

    func completeStep() {
        flowController.makeCurrentStepDone(extractedInformation: signedOutputs(), timeStarted: timeStarted)
        flowController.naveToNextStep()
    }

    func backClick() { flowController.backClick() }

    // MARK: Signing helpers

    private func signedFileName(_ templateId: Int) -> String {
        if selectedTemplates.count <= 1 { return "SignedDocument.pdf" }
        let index = selectedTemplates.firstIndex(where: { $0.templateId == templateId }) ?? 0
        return "SignedDocument_\(index + 1).pdf"
    }

    private func signedOutputs() -> [String: String] {
        var extracted: [String: String] = [:]
        let outputProperties = flowController.getCurrentStep()?.stepDefinition?.outputProperties ?? []
        for outputProperty in outputProperties where outputProperty.key.contains("OnBoardMe_ContextAwareSigning_DocumentURL") {
            extracted[outputProperty.key] =
                documentWithTokensAndSigned.first?.signatureResponseModel.signedDocumentUri ?? ""
        }
        return extracted
    }

    /// The callback does not say which document a response belongs to, so responses are matched
    /// in the order the requests were sent. If SignatureResponseModel carries a documentId /
    /// templateInstanceId, match on that here instead.
    private func takePendingDocument() -> DocumentWithTokensModel? {
        approvedDocuments.isEmpty ? nil : approvedDocuments.removeFirst()
    }

    private func storeSignedDocument(templateId: Int, signatureResponseModel: SignatureResponseModel) {
        if documentWithTokensAndSigned.contains(where: { $0.templateId == templateId }) { return }
        documentWithTokensAndSigned.append(
            DocumentWithTokensAndSinged(templateId: templateId, signatureResponseModel: signatureResponseModel)
        )
        if contextAwareSigningObject?.data.autoDownload == true {
            pendingAutoDownloads.append(templateId)
        }
    }

    private func finishSigningRoundIfDone() {
        let total = totalDocuments()
        if total > 0 && documentWithTokensAndSigned.count >= total {
            signaturesInFlight = 0
            errorMessage = nil
            eventType = .onSignature
            clickLoading = false
            if let step = flowController.getCurrentStep() {
                flowController.trackProgress(
                    currentStep: step,
                    inputData: signedOutputs(),
                    response: "Completed",
                    status: "InProgress"
                )
            }
        } else if signaturesInFlight == 0 {
            clickLoading = false
        }

        // iOS can only show one share sheet, so auto-downloads are shared together once the round ends.
        if signaturesInFlight == 0 && !pendingAutoDownloads.isEmpty {
            let ids = pendingAutoDownloads
            pendingAutoDownloads.removeAll()
            downloadAndShare(templateIds: ids)
        }
    }

    private func downloadAndShare(templateIds: [Int]) {
        let items: [(URL, String)] = templateIds.compactMap { id in
            guard let s = signed(for: id), let url = URL(string: s.signatureResponseModel.signedDocumentUri) else { return nil }
            return (url, signedFileName(id))
        }
        guard !items.isEmpty else { return }

        Task {
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("SignedDocuments_\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

            var files: [URL] = []
            for (url, name) in items {
                do {
                    let (data, _) = try await URLSession.shared.data(from: url)
                    let fileURL = folder.appendingPathComponent(name)
                    try data.write(to: fileURL, options: [.atomic])
                    files.append(fileURL)
                } catch {}
            }
            await MainActor.run {
                if !files.isEmpty { self.shareFile = ShareFile(urls: files) }
            }
        }
    }

    // MARK: Data helpers

    private func getValueByKey(_ key: String) -> String {
        for step in flowController.getAllDoneSteps() {
            let list = step.submitRequestModel?.extractedInformation ?? [:]
            for info in list where info.key == key {
                return info.value
            }
        }
        return ""
    }

    private func getValuesByKeys(_ keys: [String]) -> String {
        var results: [String: String] = [:]
        for step in flowController.getAllDoneSteps() {
            let infoList = step.submitRequestModel?.extractedInformation ?? [:]
            for info in infoList where keys.contains(info.key) && results[info.key] == nil {
                results[info.key] = info.value
            }
        }
        return keys.compactMap { results[$0] }.joined(separator: ", ")
    }

    private func getFaceImage(key: String) -> String {
        var result = ""
        for step in flowController.getAllDoneSteps() {
            let infoList = step.submitRequestModel?.extractedInformation ?? [:]
            for info in infoList where info.key == key {
                result = info.value
            }
        }
        return result
    }

    private static func cleanConfirmation(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var text = raw
        if let data = raw.data(using: .utf8),
           let att = try? NSAttributedString(
               data: data,
               options: [
                   .documentType: NSAttributedString.DocumentType.html,
                   .characterEncoding: String.Encoding.utf8.rawValue
               ],
               documentAttributes: nil
           ) {
            text = att.string
        }
        return text
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: SDK callbacks (all state changes happen on the main thread)

    func onHasTokens(
        templateId: Int,
        documentTokens: [TokensMappings],
        contextAwareSigningModel: ContextAwareSigningModel
    ) {
        DispatchQueue.main.async {
            self.contextAwareSigningObject = contextAwareSigningModel
            // NSAttributedString HTML parsing must run on the main thread.
            self.confirmationCleaned = Self.cleanConfirmation(contextAwareSigningModel.data.confirmationMessage ?? "")

            if !self.selectedTemplates.contains(where: { $0.templateId == templateId }) {
                self.selectedTemplates.append(
                    SelectedTemplatesTokens(
                        templateId: templateId,
                        templateName: FlowStrings.agreement,
                        documentTokens: documentTokens
                    )
                )
            }
            if self.documentStatus[templateId] == nil {
                self.documentStatus[templateId] = .notOpened
            }

            if contextAwareSigningModel.data.selectedTemplates.count == self.selectedTemplates.count {
                self.eventType = .onTokensComplete
            }
        }
    }

    func onCreateUserDocumentInstance(userDocumentResponseModel: CreateUserDocumentResponseModel) {
        DispatchQueue.main.async {
            if let stepId = self.flowController.getCurrentStep()?.stepDefinition?.stepId {
                CreateUserDocumentObject.shared.set(userDocumentResponseModel, stepId: stepId)
            }
            if let tid = self.currentTemplateId,
               !self.documentWithTokensObject.contains(where: { $0.templateId == tid }) {
                self.documentWithTokensObject.append(
                    DocumentWithTokensModel(templateId: tid, createUserDocumentResponseModel: userDocumentResponseModel)
                )
            }
            self.currentTemplateId = nil
            self.eventType = .onTokensComplete
            self.clickLoading = false
        }
    }

    func onSignature(signatureResponseModel: SignatureResponseModel) {
        DispatchQueue.main.async {
            if let stepId = self.flowController.getCurrentStep()?.stepDefinition?.stepId {
                SignatureResponseObject.shared.set(signatureResponseModel, stepId: stepId)
            }
            self.signaturesInFlight = max(self.signaturesInFlight - 1, 0)
            if let doc = self.takePendingDocument() {
                self.storeSignedDocument(templateId: doc.templateId, signatureResponseModel: signatureResponseModel)
            }
            self.finishSigningRoundIfDone()
        }
    }

    func onError(message: String) {
        DispatchQueue.main.async {
            if self.signaturesInFlight > 0 {
                // One of the parallel signatures failed; wait for the rest, then let the user retry.
                self.signaturesInFlight -= 1
                _ = self.takePendingDocument()
                self.errorMessage = FlowStrings.somethingWentWrong
                self.finishSigningRoundIfDone()
            } else if self.eventType == .onTokensComplete {
                // Creating a document instance failed; stay on the screen so the user can retry.
                self.currentTemplateId = nil
                self.errorMessage = FlowStrings.somethingWentWrong
                self.clickLoading = false
            } else {
                self.eventType = .onError
                self.clickLoading = false
            }
        }
    }

    // MARK: Restore path (single stored document per step), kept for compatibility

    func buildOnCreateUserDocumentInstance(userDocumentResponseModel: CreateUserDocumentResponseModel) {
        DispatchQueue.main.async {
            self.checked = true
            guard let tid = self.selectedTemplates.first?.templateId else { return }
            if !self.documentWithTokensObject.contains(where: { $0.templateId == tid }) {
                self.documentWithTokensObject.append(
                    DocumentWithTokensModel(templateId: tid, createUserDocumentResponseModel: userDocumentResponseModel)
                )
            }
            self.documentStatus[tid] = .reviewed
            self.eventType = .onTokensComplete

            if let stepId = self.flowController.getCurrentStep()?.stepDefinition?.stepId,
               let signatureModel = SignatureResponseObject.shared.get(stepId: stepId) {
                self.applyRestoredSignature(signatureModel)
            }
        }
    }

    func buildOnSignature(signatureResponseModel: SignatureResponseModel) {
        DispatchQueue.main.async { self.applyRestoredSignature(signatureResponseModel) }
    }

    private func applyRestoredSignature(_ model: SignatureResponseModel) {
        guard let first = documentWithTokensObject.first else { return }
        storeSignedDocument(templateId: first.templateId, signatureResponseModel: model)
        finishSigningRoundIfDone()
    }
}

// MARK: - Multiple Files Context Aware Screen

public struct MultipleFilesContextAwareScreen: View {

    @StateObject private var vm: MultipleFilesContextAwareViewModel
    private let steps = LocalStepsObject.shared.get()

    @State private var screen: SigningScreen = .documents
    @State private var signatureB64: String = ""
    @State private var pageInfo: (page: Int, pages: Int) = (0, 0)
    @State private var isNavigating: Bool = false

    // OTP states
    @State private var otpValue: String = ""
    @State private var isOtpValidated: Bool = false
    @State private var verifyOtpRequestOtpModel: VerifyOtpRequestOtpModel? = nil

    private let flowController: FlowController

    public init(flowController: FlowController) {
        self.flowController = flowController
        _vm = StateObject(wrappedValue: MultipleFilesContextAwareViewModel(flowController: flowController))
    }

    // Restore entry points kept for compatibility.
    public func buildOnCreateUserDocumentInstance(userDocumentResponseModel: CreateUserDocumentResponseModel) {
        vm.buildOnCreateUserDocumentInstance(userDocumentResponseModel: userDocumentResponseModel)
    }

    public func buildOnSignature(signatureResponseModel: SignatureResponseModel) {
        vm.buildOnSignature(signatureResponseModel: signatureResponseModel)
    }

    // MARK: Derived

    private var enableOtp: Bool { vm.contextAwareSigningObject?.data.enableOtp == true }
    private var otpInputType: Int? { vm.contextAwareSigningObject?.data.otpInputType }
    private var enableDigitalSignature: Bool { vm.contextAwareSigningObject?.data.hideSignatureBoard == false }

    private var canSign: Bool {
        let hasSignature = !signatureB64.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let base: Bool
        if enableOtp {
            base = enableDigitalSignature ? (isOtpValidated && hasSignature) : isOtpValidated
        } else {
            base = enableDigitalSignature ? hasSignature : true
        }
        return base && vm.checked
    }

    private var total: Int { vm.selectedTemplates.count }
    private var isSingle: Bool { total == 1 }
    private var allSigned: Bool { vm.eventType == .onSignature }
    private var allReviewed: Bool {
        total > 0 && vm.selectedTemplates.allSatisfy { vm.status(of: $0.templateId) == .reviewed }
    }

    private func name(_ index: Int, _ t: SelectedTemplatesTokens) -> String {
        total > 1 ? "\(t.templateName) \(index + 1)" : t.templateName
    }

    // MARK: Navigation

    private func handleBack() {
        if screen == .consent && vm.clickLoading { return } // don't leave while signatures are in flight
        if screen != .documents {
            screen = .documents
        } else {
            vm.backClick()
        }
    }

    private func onNext() {
        guard !isNavigating else { return }
        isNavigating = true
        vm.completeStep()
    }

    // MARK: Body

    public var body: some View {
        BaseBackgroundContainer {
            VStack(spacing: 0) {
                VStack(spacing: 10) {
                    ProgressStepperView(steps: steps ?? [], bundle: .main, onBack: { vm.backClick() })
                }
                .padding(.top, 20)

                ScrollView {
                    VStack(spacing: 0) {
                        mainContent
                        Spacer(minLength: 24)
                    }
                    .padding(.top, 30)
                }

                bottomActions
            }
            .topBarBackLogo { handleBack() }
        }
        .onAppear { isNavigating = false }
        .sheet(item: $vm.shareFile) { file in
            ShareSheet(items: file.urls)
        }
        .modifier(InterceptSystemBack(action: handleBack))
        .task { vm.start() }
        .onChange(of: allSigned) { signed in
            if signed { screen = .documents }
        }
        .onChange(of: screen) { _ in pageInfo = (0, 0) }
        .ignoresSafeArea(.keyboard, edges: .bottom)
    }

    // MARK: Main content

    @ViewBuilder
    private var mainContent: some View {
        switch vm.eventType {
        case .onSend:
            CenteredLoader()

        case .onError:
            Text(FlowStrings.somethingWentWrong)
                .font(.system(size: 15))
                .foregroundColor(Color(BaseTheme.baseTextColor))
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 25)

        case .onTokensComplete, .onSignature:
            switch screen {
            case .documents:
                if allSigned { signedList } else { documentList }
            case .review(let templateId):
                reviewView(templateId: templateId)
            case .consent:
                consentView
            case .viewSigned(let templateId):
                let signed = vm.signed(for: templateId)
                DocumentPageFromUrlView(
                    url: signed?.signatureResponseModel.signedDocumentUri,
                    isLoading: signed == nil,
                    onCancel: { screen = .documents }
                )
            }
        }
    }

    // 1. Document list
    private var documentList: some View {
        VStack(spacing: 0) {
            DocumentsHeader(
                model: vm.contextAwareSigningObject,
                defaultTitle: vm.defaultTitle.isEmpty ? SigningStrings.documentsToSign : vm.defaultTitle,
                fallbackSubtitle: isSingle ? SigningStrings.reviewAndSignDocument : SigningStrings.signDocumentsOnce(total)
            )
            Spacer().frame(height: 16)
            VStack(spacing: 0) {
                ForEach(Array(vm.selectedTemplates.enumerated()), id: \.element.templateId) { index, t in
                    let (label, color) = chip(for: vm.status(of: t.templateId))
                    SigningDocumentRow(
                        title: name(index, t),
                        chipLabel: label,
                        chipColor: color,
                        trailing: vm.documentPageCounts[t.templateId].map { SigningStrings.pagesCount($0) },
                        trailingColor: Color(BaseTheme.baseTextColor).opacity(0.6),
                        onTap: { screen = .review(templateId: t.templateId) }
                    )
                }
            }
            .padding(.horizontal, 25)
        }
    }

    private func chip(for status: DocumentReviewStatus) -> (String, Color) {
        switch status {
        case .notOpened: return (SigningStrings.statusNotOpened, Color(BaseTheme.baseTextColor).opacity(0.55))
        case .opened: return (SigningStrings.statusOpened, Color(BaseTheme.baseAccentColor))
        case .reviewed: return (SigningStrings.statusReviewed, Color(BaseTheme.baseGreenColor))
        }
    }

    // 4. Signed list
    private var signedList: some View {
        VStack(spacing: 0) {
            SimpleStepHeader(
                title: isSingle ? SigningStrings.documentSigned : SigningStrings.documentsSigned(total),
                subtitle: isSingle ? SigningStrings.documentSealed : SigningStrings.eachSealedSeparately
            )
            Spacer().frame(height: 16)
            VStack(spacing: 0) {
                ForEach(Array(vm.selectedTemplates.enumerated()), id: \.element.templateId) { index, t in
                    let isSigned = vm.signed(for: t.templateId) != nil
                    SigningDocumentRow(
                        title: name(index, t),
                        chipLabel: isSigned ? SigningStrings.statusSigned : SigningStrings.statusReviewed,
                        chipColor: Color(BaseTheme.baseGreenColor),
                        trailing: SigningStrings.view,
                        trailingColor: Color(BaseTheme.baseAccentColor),
                        onTap: { if isSigned { screen = .viewSigned(templateId: t.templateId) } }
                    )
                }
            }
            .padding(.horizontal, 25)
        }
    }

    // 2. Review
    private func reviewView(templateId: Int) -> some View {
        let index = vm.selectedTemplates.firstIndex(where: { $0.templateId == templateId }) ?? 0
        let template = vm.selectedTemplates.first(where: { $0.templateId == templateId })
        let document = vm.document(for: templateId)
        let reviewed = vm.status(of: templateId) == .reviewed
        let viewerHeight = max(UIScreen.main.bounds.height - 360, 320)

        return VStack(spacing: 0) {
            SimpleStepHeader(
                title: template.map { name(index, $0) } ?? "",
                subtitle: isSingle ? nil : SigningStrings.documentXOfY(index + 1, total)
            )
            Spacer().frame(height: 16)

            Group {
                if let document {
                    ScrollTrackedPdfViewer(
                        base64Data: document.templateInstance,
                        onPageInfo: { page, pages in
                            pageInfo = (page, pages)
                            vm.setPageCount(templateId, pages)
                        },
                        onReachedEnd: { vm.markReviewed(templateId) }
                    )
                } else {
                    ZStack {
                        Color(BaseTheme.fieldColor)
                        if vm.clickLoading {
                            ProgressView()
                                .progressViewStyle(.circular)
                                .tint(Color(BaseTheme.baseTextColor))
                                .scaleEffect(1.2)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: viewerHeight)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.gray, lineWidth: 1))
            .padding(.horizontal, 25)

            Spacer().frame(height: 12)

            HStack(spacing: 10) {
                if pageInfo.pages > 0 {
                    Text(SigningStrings.pageXOfY(pageInfo.page, pageInfo.pages))
                        .font(.system(size: 13))
                        .foregroundColor(Color(BaseTheme.baseTextColor).opacity(0.7))
                }
                StatusChip(
                    label: reviewed ? SigningStrings.statusReviewed : SigningStrings.statusOpened,
                    color: reviewed ? Color(BaseTheme.baseGreenColor) : Color(BaseTheme.baseAccentColor)
                )
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 25)
        }
        // Same as Android's LaunchedEffect: create the instance the first time it is opened
        // (and again after the user taps Retry), then mark it opened once it is shown.
        .task(id: ReviewTrigger(
            templateId: templateId,
            hasDocument: document != nil,
            loading: vm.clickLoading,
            hasError: vm.errorMessage != nil
        )) {
            if let template, document == nil, !vm.clickLoading, vm.errorMessage == nil {
                vm.openDocument(template)
            }
            if document != nil {
                vm.markOpened(templateId)
            }
        }
    }

    // 3. Consent and sign
    private var consentView: some View {
        VStack(spacing: 0) {
            SimpleStepHeader(
                title: SigningStrings.consentAndSign,
                subtitle: isSingle ? SigningStrings.coversDocument : SigningStrings.coversAllDocuments(total)
            )

            if !vm.confirmationCleaned.isEmpty {
                Spacer().frame(height: 10)
                Text(vm.confirmationCleaned)
                    .font(.system(size: 12, weight: .light))
                    .lineSpacing(4)
                    .foregroundColor(Color(BaseTheme.baseTextColor))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 25)
            }

            Spacer().frame(height: 12)

            Button {
                if !vm.clickLoading { vm.checked.toggle() }
            } label: {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: vm.checked ? "checkmark.square.fill" : "square")
                        .font(.system(size: 20))
                        .foregroundColor(Color(BaseTheme.baseAccentColor))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(FlowStrings.agreeToTerms)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(Color(BaseTheme.baseTextColor))
                        ForEach(Array(vm.selectedTemplates.enumerated()), id: \.element.templateId) { index, t in
                            Text(name(index, t))
                                .font(.system(size: 13))
                                .foregroundColor(Color(BaseTheme.baseTextColor).opacity(0.8))
                        }
                    }
                    Spacer()
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 25)

            Spacer().frame(height: 20)

            if enableOtp && !isOtpValidated, let model = vm.contextAwareSigningObject {
                if otpInputType == OtpChannelEnum.email.rawValue {
                    SigningEmailWithOtp(
                        title: FlowStrings.emailVerificationTitle,
                        contextAwareSigningModel: model,
                        flowController: flowController,
                        onValueChange: { value in otpValue = value },
                        onValid: { response in
                            verifyOtpRequestOtpModel = response
                            isOtpValidated = true
                        }
                    )
                    .padding(.horizontal, 25)
                } else {
                    SigningPhoneWithOtp(
                        title: FlowStrings.phoneNumberTitle,
                        contextAwareSigningModel: model,
                        flowController: flowController,
                        onValueChange: { value in otpValue = value },
                        onValid: { response in
                            verifyOtpRequestOtpModel = response
                            isOtpValidated = true
                        }
                    )
                    .padding(.horizontal, 25)
                }
            } else if enableDigitalSignature {
                SignaturePadContainer(signatureBase64: $signatureB64, isLoading: vm.clickLoading)
            } else if vm.clickLoading {
                CenteredLoader()
            }
        }
    }

    // MARK: Bottom actions

    @ViewBuilder
    private var bottomActions: some View {
        VStack(spacing: 8) {
            if vm.errorMessage != nil && vm.eventType == .onTokensComplete {
                ErrorBanner(
                    message: vm.errorMessage ?? FlowStrings.somethingWentWrong,
                    retryLabel: SigningStrings.retry,
                    onRetry: { vm.dismissError() }
                )
            }

            if vm.eventType == .onTokensComplete || vm.eventType == .onSignature {
                switch screen {
                case .documents:
                    if allSigned {
                        OutlineButton(
                            title: isSingle ? SigningStrings.download : SigningStrings.downloadAll,
                            cornerRadius: 28,
                            borderColor: Color(BaseTheme.baseAccentColor),
                            textColor: Color(BaseTheme.baseAccentColor),
                            height: 55,
                            action: { vm.downloadAll() }
                        )
                        nextButton
                    } else {
                        if !allReviewed {
                            Text(isSingle ? SigningStrings.reviewDocumentToContinue : SigningStrings.reviewAllToContinue(total))
                                .font(.system(size: 13))
                                .foregroundColor(Color(BaseTheme.baseTextColor).opacity(0.7))
                                .multilineTextAlignment(.center)
                        }
                        BaseClickButton(
                            title: isSingle ? SigningStrings.signDocument : SigningStrings.signAllDocuments,
                            verticalPadding: 18,
                            enabled: allReviewed
                        ) {
                            if allReviewed { screen = .consent }
                        }
                    }

                case .review:
                    BaseClickButton(title: SigningStrings.backToDocuments, verticalPadding: 18, enabled: true) {
                        screen = .documents
                    }

                case .consent:
                    if !vm.clickLoading {
                        BaseClickButton(
                            title: enableOtp && !isOtpValidated
                                ? FlowStrings.validateOtpFirst
                                : (isSingle ? SigningStrings.signDocument : SigningStrings.signNDocuments(total)),
                            verticalPadding: 18,
                            enabled: canSign
                        ) {
                            guard canSign else { return }
                            let signature = enableDigitalSignature ? signatureB64 : ""
                            vm.signAll(signature: signature, verifyOtpRequestOtpModel: verifyOtpRequestOtpModel)
                        }
                    }

                case .viewSigned:
                    EmptyView()
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 20)
    }

    @ViewBuilder
    private var nextButton: some View {
        if vm.contextAwareSigningObject?.data.isNormalClick == true {
            BaseClickButton(title: FlowStrings.next, verticalPadding: 18, enabled: true) {
                onNext()
            }
        } else {
            BaseSliderClick(
                onNext: { onNext() },
                label: FlowStrings.next,
                icon: "checkmark",
                isActive: true
            )
        }
    }
}

fileprivate struct ReviewTrigger: Hashable {
    let templateId: Int
    let hasDocument: Bool
    let loading: Bool
    let hasError: Bool
}

// MARK: - Small views

fileprivate struct CenteredLoader: View {
    var body: some View {
        ProgressView()
            .progressViewStyle(.circular)
            .tint(Color(BaseTheme.baseTextColor))
            .scaleEffect(1.2)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 50)
    }
}

fileprivate struct SimpleStepHeader: View {
    let title: String
    let subtitle: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 23, weight: .bold))
                .foregroundColor(Color(BaseTheme.baseTextColor))
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(Color(BaseTheme.baseTextColor).opacity(0.65))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 25)
    }
}

/// Logo variant when svgLogoUrl + header + subHeader are set, otherwise a plain header with a fallback subtitle.
fileprivate struct DocumentsHeader: View {
    let model: ContextAwareSigningModel?
    let defaultTitle: String
    let fallbackSubtitle: String

    var body: some View {
        let header = model?.data.header ?? ""
        let subHeader = model?.data.subHeader ?? ""
        let logo = model?.data.svgLogoUrl ?? ""

        if !logo.isEmpty && !header.isEmpty && !subHeader.isEmpty {
            VStack(spacing: 5) {
                LogoSvgUrl(url: logo)
                    .frame(width: 80, height: 80)
                Text(header)
                    .font(.system(size: 25, weight: .bold))
                    .foregroundColor(Color(BaseTheme.baseTextColor))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)
                Text(subHeader)
                    .font(.system(size: 15, weight: .regular))
                    .foregroundColor(Color(BaseTheme.baseTextColor).opacity(0.5))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)
            }
            .frame(maxWidth: .infinity)
        } else {
            SimpleStepHeader(
                title: model?.data.header ?? defaultTitle,
                subtitle: model?.data.subHeader ?? fallbackSubtitle
            )
        }
    }
}

fileprivate struct StatusChip: View {
    let label: String
    let color: Color

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(color)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Capsule().fill(color.opacity(0.15)))
    }
}

fileprivate struct SigningDocumentRow: View {
    let title: String
    let chipLabel: String
    let chipColor: Color
    let trailing: String?
    let trailingColor: Color
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(Color(BaseTheme.baseTextColor))
                HStack {
                    StatusChip(label: chipLabel, color: chipColor)
                    Spacer()
                    if let trailing {
                        Text(trailing)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(trailingColor)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(BaseTheme.fieldColor))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 6)
    }
}

fileprivate struct ErrorBanner: View {
    let message: String
    let retryLabel: String
    let onRetry: () -> Void

    var body: some View {
        HStack {
            Text(message)
                .font(.system(size: 13))
                .foregroundColor(Color(BaseTheme.baseRedColor))
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: onRetry) {
                Text(retryLabel)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Color(BaseTheme.baseAccentColor))
            }
            .buttonStyle(.plain)
            .padding(.leading, 12)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(BaseTheme.baseRedColor).opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

fileprivate struct SignaturePadContainer: View {
    @Binding var signatureBase64: String
    var isLoading: Bool

    var body: some View {
        SignaturePad(title: FlowStrings.signature, isLoading: isLoading) { b64 in
            signatureBase64 = b64
        }
        .frame(maxWidth: .infinity)
        .frame(height: 220)
        .padding(.horizontal, 25)
    }
}

private struct OutlineButton: View {
    let title: String
    let cornerRadius: CGFloat
    let borderColor: Color
    let textColor: Color
    let height: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 16, weight: BaseTheme.baseClickFontWeight))
                .foregroundColor(textColor)
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .contentShape(Rectangle())
        }
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius)
                .stroke(borderColor, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
    }
}

// MARK: - Signed document viewer (after signature)

fileprivate struct DocumentPageFromUrlView: View {
    let url: String?
    let isLoading: Bool
    let onCancel: () -> Void

    @State private var shareFile: ShareFile? = nil
    @State private var showFullScreen: Bool = false

    private var pdfHeight: CGFloat {
        UIScreen.main.bounds.height - 350
    }

    var body: some View {
        VStack(spacing: 15) {
            if isLoading {
                ZStack {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color(BaseTheme.fieldColor))
                    ProgressView()
                        .progressViewStyle(.circular)
                        .tint(Color(BaseTheme.baseTextColor))
                        .scaleEffect(1.2)
                }
                .frame(maxWidth: .infinity)
                .frame(height: pdfHeight)
                .padding(.horizontal, 15)
            } else if let url {
                BasePDFCardViewFomUrl(
                    urlString: url,
                    tintColor: BaseTheme.baseTextColor,
                    onDownloadTap: { downloadAndShare(url) },
                    onFullScreenTap: { showFullScreen = true }
                )
                .frame(height: pdfHeight)
                .padding(.horizontal, 15)
            }

            OutlineButton(
                title: FlowStrings.cancel,
                cornerRadius: 28,
                borderColor: Color(BaseTheme.baseAccentColor),
                textColor: Color(BaseTheme.baseAccentColor),
                height: 55,
                action: onCancel
            )
            .padding(.horizontal, 15)
        }
        .sheet(item: $shareFile) { file in
            ShareSheet(items: file.urls)
        }
        .fullScreenCover(isPresented: $showFullScreen) {
            if let url { FullScreenPDFView(urlString: url) }
        }
    }

    private func downloadAndShare(_ urlString: String) {
        guard let u = URL(string: urlString) else { return }
        Task {
            do {
                let (data, _) = try await URLSession.shared.data(from: u)
                let fileURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("SignedDocument_\(UUID().uuidString).pdf")
                try data.write(to: fileURL, options: [.atomic])
                await MainActor.run { shareFile = ShareFile(url: fileURL) }
            } catch {}
        }
    }
}

// MARK: - Scroll-tracked PDF viewer
// Shows a base64 PDF and reports the current page and when the user has reached the end.

fileprivate struct ScrollTrackedPdfViewer: View {
    let base64Data: String
    let onPageInfo: (_ currentPage: Int, _ totalPages: Int) -> Void
    let onReachedEnd: () -> Void

    private enum LoadState {
        case loading
        case ready(PDFDocument)
        case failed
    }

    @State private var loadState: LoadState = .loading

    var body: some View {
        ZStack {
            switch loadState {
            case .loading:
                Color(BaseTheme.fieldColor)
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(Color(BaseTheme.baseTextColor))
                    .scaleEffect(1.2)

            case .ready(let document):
                TrackedPDFKitView(document: document, onPageInfo: onPageInfo, onReachedEnd: onReachedEnd)

            case .failed:
                // Scrolling can't be tracked in the fallback viewer, so the document counts as reviewed once shown.
                PdfViewerFromBase64(base64Data: base64Data)
                    .onAppear { onReachedEnd() }
            }
        }
        .task(id: base64Data) {
            loadState = .loading
            let raw = base64Data
            let data = await Task.detached(priority: .userInitiated) { () -> Data? in
                let clean: String
                if let range = raw.range(of: "base64,") {
                    clean = String(raw[range.upperBound...])
                } else {
                    clean = raw
                }
                return Data(base64Encoded: clean, options: .ignoreUnknownCharacters)
            }.value

            if let data, let document = PDFDocument(data: data), document.pageCount > 0 {
                loadState = .ready(document)
            } else {
                loadState = .failed
            }
        }
    }
}

fileprivate struct TrackedPDFKitView: UIViewRepresentable {
    let document: PDFDocument
    let onPageInfo: (Int, Int) -> Void
    let onReachedEnd: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.autoScales = true
        view.backgroundColor = UIColor(red: 0.93, green: 0.93, blue: 0.93, alpha: 1)
        view.document = document
        context.coordinator.update(onPageInfo: onPageInfo, onReachedEnd: onReachedEnd)
        context.coordinator.attach(to: view)
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        context.coordinator.update(onPageInfo: onPageInfo, onReachedEnd: onReachedEnd)
        if view.document !== document {
            view.document = document
            context.coordinator.reset()
        }
    }

    static func dismantleUIView(_ uiView: PDFView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class Coordinator: NSObject {
        private struct Snapshot: Equatable {
            let page: Int
            let atEnd: Bool
        }

        private var onPageInfo: ((Int, Int) -> Void)?
        private var onReachedEnd: (() -> Void)?
        private weak var pdfView: PDFView?
        private weak var scrollView: UIScrollView?
        private var observations: [NSKeyValueObservation] = []
        private var last: Snapshot?

        func update(onPageInfo: @escaping (Int, Int) -> Void, onReachedEnd: @escaping () -> Void) {
            self.onPageInfo = onPageInfo
            self.onReachedEnd = onReachedEnd
        }

        func attach(to view: PDFView) {
            pdfView = view
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(pageChanged),
                name: .PDFViewPageChanged,
                object: view
            )
            scheduleEvaluate()
        }

        func reset() {
            last = nil
            scheduleEvaluate()
        }

        func detach() {
            NotificationCenter.default.removeObserver(self)
            observations.forEach { $0.invalidate() }
            observations.removeAll()
        }

        @objc private func pageChanged() { scheduleEvaluate() }

        // Always evaluate asynchronously so SwiftUI state is never changed during a view update.
        private func scheduleEvaluate() {
            DispatchQueue.main.async { [weak self] in self?.evaluate() }
        }

        private func hookScrollViewIfNeeded() {
            guard scrollView == nil, let pdfView, let sv = Self.findScrollView(in: pdfView) else { return }
            scrollView = sv
            observations = [
                sv.observe(\.contentOffset, options: [.new]) { [weak self] _, _ in self?.scheduleEvaluate() },
                sv.observe(\.contentSize, options: [.new]) { [weak self] _, _ in self?.scheduleEvaluate() },
                sv.observe(\.bounds, options: [.new]) { [weak self] _, _ in self?.scheduleEvaluate() }
            ]
        }

        private static func findScrollView(in view: UIView) -> UIScrollView? {
            for sub in view.subviews {
                if let sv = sub as? UIScrollView { return sv }
                if let sv = findScrollView(in: sub) { return sv }
            }
            return nil
        }

        private func evaluate() {
            hookScrollViewIfNeeded()
            guard let pdfView, let document = pdfView.document, document.pageCount > 0 else { return }
            let total = document.pageCount

            var atEnd = false
            if let sv = scrollView, sv.bounds.height > 0, sv.contentSize.height > 0 {
                let visibleBottom = sv.contentOffset.y + sv.bounds.height - sv.adjustedContentInset.bottom
                atEnd = visibleBottom >= sv.contentSize.height - 4
            }

            let current = pdfView.currentPage.map { document.index(for: $0) + 1 } ?? 1
            let page = atEnd ? total : min(max(current, 1), total)

            let snapshot = Snapshot(page: page, atEnd: atEnd)
            guard snapshot != last else { return }
            last = snapshot

            onPageInfo?(page, total)
            if atEnd { onReachedEnd?() }
        }
    }
}
