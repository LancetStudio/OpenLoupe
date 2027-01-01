import OpenLoupeCore
import SwiftUI
import UniformTypeIdentifiers

@main
struct OpenLoupeMobileApp: App {
    var body: some Scene {
        WindowGroup {
            MobileWorkspace()
                .loupeIconStyle()
                .environment(\.locale, AppLanguageStore.shared.effectiveLocale)
        }
    }
}

private struct MobileWorkspace: View {
    @State private var controller = SlideDocumentController()
    @State private var picker: PickerTarget?
    @State private var showingPicker = false
    @Environment(\.undoManager) private var undoManager
    private let purchase = PurchaseManager.shared

    private enum PickerTarget {
        case slide, folder, companion(SlideDocumentController.FolderRequest)

        var types: [UTType] {
            switch self {
            case .slide: [.data] // Some file providers report proprietary slides as generic data.
            case .folder, .companion: [.folder]
            }
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let meta = controller.metadata {
                    MobileViewer(controller: controller, meta: meta)
                        .id(controller.slideGeneration)
                } else {
                    SlideWelcome(controller: controller, openFile: { choose(.slide) }, openFolder: { choose(.folder) })
                        .toolbar {
                            #if OPENLOUPE_APPSTORE
                            ToolbarItem(placement: .topBarTrailing) {
                                Button {
                                    purchase.presentOffer(in: .mainWindowOwner(controller.windowID))
                                } label: {
                                    Label("Purchase & Trial", systemImage: "person.crop.circle")
                                }
                                .accessibilityIdentifier("welcome.purchase")
                            }
                            #endif
                            ToolbarItem(placement: .topBarTrailing) { languageMenu }
                        }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .disabled(controller.isLoading)
            .overlay {
                if controller.isLoading {
                    VStack(spacing: 16) {
                        ProgressView("Opening slide…")
                        Button("Cancel", role: .cancel) { controller.cancelOpening() }
                    }
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22))
                }
            }
        }
        .fileImporter(
            isPresented: $showingPicker,
            allowedContentTypes: picker?.types ?? [.data],
            allowsMultipleSelection: false
        ) { result in
            let currentPicker = picker
            picker = nil
            switch result {
            case .success(let urls):
                guard let url = urls.first else {
                    if case .companion(let request) = currentPicker {
                        controller.cancelPendingFolderRequest(requestID: request.id)
                    }
                    return
                }
                let token = SecurityScopedToken(url: url)
                if case .companion(let request) = currentPicker {
                    controller.openSlide(at: request.file, companionDirectoryURL: url, requestID: request.id, acquiredToken: token)
                } else {
                    controller.openSlide(at: url, acquiredToken: token)
                }
            case .failure(let error):
                if case .companion(let request) = currentPicker {
                    controller.cancelPendingFolderRequest(requestID: request.id)
                }
                if (error as? CocoaError)?.code != .userCancelled {
                    controller.presentError(titleKey: "Unable to Open Slide", error: error)
                }
            }
        } onCancellation: {
            let currentPicker = picker
            picker = nil
            if case .companion(let request) = currentPicker {
                controller.cancelPendingFolderRequest(requestID: request.id)
            }
        }
        .alert("Grant Access to MRXS Data Folder", isPresented: Binding(
            get: { controller.folderRequest != nil },
            set: { if !$0 { controller.folderRequest = nil } }
        ), presenting: controller.folderRequest) { request in
            Button("Grant Folder Access") { choose(.companion(request)) }
            Button("Cancel", role: .cancel) {
                controller.cancelPendingFolderRequest(requestID: request.id)
            }
        } message: { request in
            Text(AppLanguageStore.shared.format(
                request.mismatch ? "This folder does not match. Select the folder named '%@' or open the data folder directly." :
                "Allow OpenLoupe to read the companion data folder '%@' so this MRXS slide can be opened.",
                request.expectedName
            ))
        }
        .alert(
            controller.errorTitle ?? AppLanguageStore.shared.string("OpenLoupe"),
            isPresented: Binding(
                get: { controller.errorMessage != nil },
                set: {
                    if !$0 {
                        controller.errorTitle = nil
                        controller.errorMessage = nil
                    }
                }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(controller.errorMessage ?? "")
        }
        .onAppear {
            controller.undoManager = undoManager
            purchase.registerMainWindow(controller.windowID)
            purchase.activateMainWindow(controller.windowID)
        }
        .onChange(of: undoManager) { controller.undoManager = undoManager }
        .onDisappear { purchase.unregisterMainWindow(controller.windowID) }
        .onOpenURL { url in
            guard url.isFileURL, !controller.isExportCommitting else { return }
            controller.showExportSheet = false
            controller.openSlide(at: url, acquiredToken: SecurityScopedToken(url: url))
        }
        #if OPENLOUPE_APPSTORE
        .onChange(of: purchase.accessRevocationTick) { controller.handleAccessRevoked() }
        .onChange(of: purchase.accessRestoredTick) { controller.showAccessEndedBanner = false }
        .sheet(isPresented: Binding(
            get: { purchase.isShowingMainWindowOffer(for: controller.windowID) },
            set: { purchase.setMainWindowOffer($0, for: controller.windowID) }
        ), onDismiss: {
            purchase.mainWindowOfferDidDismiss(for: controller.windowID)
            if !purchase.hasFullAccess {
                controller.releasePendingAccessTokensIfNeeded()
            }
        }) {
            PurchaseOfferView()
                .onAppear { purchase.mainWindowOfferDidAppear(for: controller.windowID) }
        }
        #endif
    }

    private func choose(_ target: PickerTarget) {
        picker = target
        showingPicker = true
    }

    private var languageMenu: some View {
        @Bindable var language = AppLanguageStore.shared
        return Menu {
            Picker("App Language", selection: $language.language) {
                Text("System Default").tag(AppLanguage.system)
                Text(verbatim: "简体中文").tag(AppLanguage.zhHans)
                Text(verbatim: "English").tag(AppLanguage.english)
            }
        } label: {
            Label("Language", systemImage: "globe")
        }
        .accessibilityIdentifier("welcome.language")
    }
}
