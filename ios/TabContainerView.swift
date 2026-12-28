import SwiftUI
import UIKit

extension NSNotification.Name {
    static let globalOperationLoading = NSNotification.Name("GlobalOperationLoading")
    static let globalOperationLoadingSuccess = NSNotification.Name("GlobalOperationLoadingSuccess")
}

enum GlobalLoadingBridge {
    static func setOperationLoading(_ isActive: Bool) {
        NotificationCenter.default.post(
            name: .globalOperationLoading,
            object: nil,
            userInfo: ["isActive": isActive]
        )
    }

    static func showOperationSuccess() {
        NotificationCenter.default.post(
            name: .globalOperationLoadingSuccess,
            object: nil
        )
    }
}

extension View {
    func bindGlobalOperationLoading(_ isActive: Bool) -> some View {
        self
            .onAppear {
                if isActive {
                    GlobalLoadingBridge.setOperationLoading(true)
                }
            }
            .onChange(of: isActive) { active in
                GlobalLoadingBridge.setOperationLoading(active)
            }
            .onDisappear {
                if isActive {
                    GlobalLoadingBridge.setOperationLoading(false)
                }
            }
    }
}

// ViewModifier for hiding scroll content background
struct HideScrollBackgroundModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
    }
}

extension View {
    func hideScrollBackground() -> some View {
        self.modifier(HideScrollBackgroundModifier())
    }

    @ViewBuilder
    func scrollDismissesKeyboardIfAvailable() -> some View {
        scrollDismissesKeyboard(.interactively)
            .scrollBounceBehavior(.always)
    }
}

struct TabContainerView: View {
    // Tab bar and navigation bar appearance is configured in AppDelegate

    @EnvironmentObject private var authService: AuthService
    @StateObject private var documentManager: DocumentManager
    @StateObject private var lockManager: LockManager
    @StateObject private var summaryCoordinator: SummaryCoordinator

    @State private var selectedTab: AppTab = .home
    @State private var lastNonSearchTab: AppTab = .home
    @AppStorage("appTheme") private var appThemeRaw = AppTheme.system.rawValue
    @AppStorage("modelReady") private var modelReady = false
    @State private var previewItem: PreviewItem?
    @State private var summaryDocument: Document?
    @AppStorage("pendingToolsDeepLink") private var pendingToolsDeepLink = ""
    @AppStorage("pendingConvertDeepLink") private var pendingConvertDeepLink = ""
    @State private var isInitialStartupLoadingVisible = true
    @State private var hasPassedStartupGate = false
    @State private var hasCheckedLaunchLock = false
    @State private var operationLoadingCount = 0
    @State private var isOperationLoadingVisible = false
    @State private var operationLoadingVisibilityToken: Int = 0
    @State private var isOperationLoadingShowingSuccess = false
    @State private var operationLoadingSuccessToken: Int = 0

    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false
    @State private var showGuestTransferPrompt = false
    @State private var pendingNewUserID: String? = nil

    private struct PreviewItem: Identifiable {
        let id: UUID
        let url: URL
        let document: Document
    }

    private enum AppTab: Hashable {
        case home
        case chat
        case tools
        case convert
        case search
    }

    private var appTheme: AppTheme {
        AppTheme(rawValue: appThemeRaw) ?? .system
    }

    init() {
        let dm = DocumentManager()
        _documentManager = StateObject(wrappedValue: dm)
        _lockManager = StateObject(wrappedValue: LockManager())
        _summaryCoordinator = StateObject(wrappedValue: SummaryCoordinator(documentManager: dm))
    }

    var body: some View {
        ZStack {
            Color(.systemGroupedBackground)
                .ignoresSafeArea()

            if !isInitialStartupLoadingVisible {
                tabRoot
                    .fullScreenCover(item: $previewItem) { item in
                        let shouldShowSummary = item.document.type != .image
                        DocumentPreviewContainerView(
                            url: item.url,
                            document: item.document,
                            onAISummary: shouldShowSummary ? {
                                previewItem = nil
                                summaryDocument = item.document
                            } : nil,
                            documentManager: documentManager
                        )
                    }
                    .sheet(item: $summaryDocument) { document in
                        DocumentSummaryView(document: document)
                            .environmentObject(documentManager)
                    }
            }

            if isOperationLoadingVisible && !isInitialStartupLoadingVisible {
                LoadingScreenView2(showsSuccess: isOperationLoadingShowingSuccess)
                    .transition(.opacity)
                    .ignoresSafeArea()
                    .zIndex(5)
            }

            if isInitialStartupLoadingVisible {
                LoadingScreenView(onContinue: finishInitialStartupLoadingIfNeeded)
                    .transition(.opacity)
                    .ignoresSafeArea()
                    .zIndex(10)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ModelDownloadDeclined"))) { _ in
            finishInitialStartupLoadingIfNeeded()
        }
        .onAppear {
            lockManager.onSignOut = {
                lockManager.isLocked = false
                lockManager.showingPasscodeEntry = false
                lockManager.passcodeEntry = ""
                authService.signOut()
            }
            // Auth state can already be restored before this view appears.
            if authService.isSignedIn, let uid = authService.currentUserID {
                completeSignIn(uid: uid)
            } else if authService.isGuestMode {
                startGuestSession()
            }
            let defaults = UserDefaults.standard
            if defaults.bool(forKey: AppConstants.UserDefaultsKeys.modelInstalled)
                || defaults.bool(forKey: "modelDownloadDeclined") {
                finishInitialStartupLoadingIfNeeded()
            }
            applyUserInterfaceStyle()
            summaryCoordinator.catchUp()
        }
        .onChange(of: modelReady) { ready in
            guard ready else { return }
            summaryCoordinator.catchUp()
            finishInitialStartupLoadingIfNeeded()
        }
        .alert("Insight", isPresented: Binding(
            get: { documentManager.storageErrorMessage != nil },
            set: { if !$0 { documentManager.storageErrorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(documentManager.storageErrorMessage ?? "")
        }
        .onChange(of: appThemeRaw) { _ in
            applyUserInterfaceStyle()
        }
        .onChange(of: authService.isSignedIn) { isSignedIn in
            if isSignedIn, let uid = authService.currentUserID {
                if authService.pendingGuestTransfer {
                    pendingNewUserID = uid
                    showGuestTransferPrompt = true
                } else {
                    completeSignIn(uid: uid)
                }
            } else if !authService.isGuestMode {
                closeOpenDocuments()
                documentManager.clearForSignOut()
                lockManager.configure(userID: "")
                hasCompletedOnboarding = false
            }
        }
        .alert("Transfer Your Documents?", isPresented: $showGuestTransferPrompt) {
            Button("Transfer Documents") {
                if let uid = pendingNewUserID {
                    documentManager.transferGuestData(toUserID: uid)
                    lockManager.configure(userID: uid)
                    hasCompletedOnboarding = UserDefaults.standard.bool(forKey: "hasCompletedOnboarding_\(uid)")
                    authService.pendingGuestTransfer = false
                    pendingNewUserID = nil
                }
            }
            Button("Start Fresh") {
                if let uid = pendingNewUserID {
                    completeSignIn(uid: uid)
                    authService.pendingGuestTransfer = false
                    pendingNewUserID = nil
                }
            }
        } message: {
            Text("You added documents while browsing as a guest. Transfer them to your account, or start with a clean slate.")
        }
        .onChange(of: authService.isGuestMode) { isGuest in
            if isGuest {
                startGuestSession()
            } else if !authService.isSignedIn {
                closeOpenDocuments()
                documentManager.clearForSignOut()
            }
        }
        .fullScreenCover(isPresented: Binding(
            get: {
                guard authService.authStateLoaded else { return false }
                if authService.isGuestMode { return false }
                return !authService.isSignedIn || !hasCompletedOnboarding
            },
            set: { _ in }
        )) {
            OnboardingContainerView()
                .environmentObject(authService)
                .environmentObject(lockManager)
        }
        .task { await AgeSignal.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            documentManager.retryLoadIfUnavailable()
            documentManager.importSharedInboxIfNeeded()
            summaryCoordinator.catchUp()
        }
        .onReceive(NotificationCenter.default.publisher(for: .globalOperationLoading)) { notification in
            guard let isActive = notification.userInfo?["isActive"] as? Bool else { return }
            if isActive {
                isOperationLoadingShowingSuccess = false
                operationLoadingCount += 1
            } else {
                operationLoadingCount = max(0, operationLoadingCount - 1)
            }
            updateOperationLoadingVisibility()
        }
        .onReceive(NotificationCenter.default.publisher(for: .globalOperationLoadingSuccess)) { _ in
            operationLoadingSuccessToken += 1
            let token = operationLoadingSuccessToken

            withAnimation(.easeIn(duration: 0.12)) {
                isOperationLoadingVisible = true
                isOperationLoadingShowingSuccess = true
            }

            Task {
                try? await Task.sleep(nanoseconds: 800_000_000)
                await MainActor.run {
                    guard operationLoadingSuccessToken == token else { return }
                    isOperationLoadingShowingSuccess = false
                    if operationLoadingCount <= 0 {
                        withAnimation(.easeOut(duration: 0.12)) {
                            isOperationLoadingVisible = false
                        }
                    }
                }
            }
        }
    }

    // MARK: - Tab Navigation

    @ViewBuilder
    private var tabRoot: some View {
        Group {
            if #available(iOS 18.0, *) {
                TabView(selection: $selectedTab) {
                    Tab(value: AppTab.home) {
                        HomeDashboardView(
                            onOpenPreview: { document, url in
                                previewItem = PreviewItem(id: document.id, url: url, document: document)
                            },
                            onShowSummary: { document in
                                summaryDocument = document
                            }
                        )
                        .environmentObject(documentManager)
                    } label: {
                        Label("Home", systemImage: "house.fill")
                    }

                    Tab(value: AppTab.chat) {
                        NativeChatView()
                            .id(documentManager.sessionId)
                            .environmentObject(documentManager)
                    } label: {
                        Label("Chat", systemImage: "bubble.left")
                    }

                    Tab(value: AppTab.tools) {
                        ToolsView()
                            .environmentObject(documentManager)
                    } label: {
                        Label("Tools", systemImage: "wand.and.stars")
                    }

                    Tab(value: AppTab.convert) {
                        ConvertView()
                            .environmentObject(documentManager)
                    } label: {
                        Label("Convert", systemImage: "arrow.triangle.2.circlepath")
                    }

                    Tab(value: AppTab.search, role: .search) {
                        SearchView(
                            onOpenPreview: { document, url in
                                previewItem = PreviewItem(id: document.id, url: url, document: document)
                            },
                            onShowSummary: { document in
                                summaryDocument = document
                            },
                            onExit: {
                                selectedTab = lastNonSearchTab
                            },
                            onOpenTools: { toolId in
                                pendingToolsDeepLink = toolId
                                selectedTab = .tools
                            },
                            onOpenConvert: { convertId in
                                pendingConvertDeepLink = convertId
                                selectedTab = .convert
                            }
                        )
                        .environmentObject(documentManager)
                    } label: {
                        Label("Search", systemImage: "magnifyingglass")
                    }
                }
                .tint(Color("Primary"))
                .accentColor(Color("Primary"))
                .legacyTransparentTabBar()
            } else {
                TabView(selection: $selectedTab) {
                    HomeDashboardView(
                        onOpenPreview: { document, url in
                            previewItem = PreviewItem(id: document.id, url: url, document: document)
                        },
                        onShowSummary: { document in
                            summaryDocument = document
                        }
                    )
                    .environmentObject(documentManager)
                    .tabItem {
                        Image(systemName: "house.fill")
                        Text("Home")
                    }
                    .tag(AppTab.home)

                    NativeChatView()
                        .id(documentManager.sessionId)
                        .environmentObject(documentManager)
                        .tabItem {
                            Image(systemName: "bubble.left")
                            Text("Chat")
                        }
                        .tag(AppTab.chat)

                    ToolsView()
                        .environmentObject(documentManager)
                        .tabItem {
                            Image(systemName: "wand.and.stars")
                            Text("Tools")
                        }
                        .tag(AppTab.tools)

                    ConvertView()
                        .environmentObject(documentManager)
                        .tabItem {
                            Image(systemName: "arrow.triangle.2.circlepath")
                            Text("Convert")
                        }
                        .tag(AppTab.convert)

                    SearchView(
                        onOpenPreview: { document, url in
                            previewItem = PreviewItem(id: document.id, url: url, document: document)
                        },
                        onShowSummary: { document in
                            summaryDocument = document
                        },
                        onExit: {
                            selectedTab = lastNonSearchTab
                        },
                        onOpenTools: { toolId in
                            pendingToolsDeepLink = toolId
                            selectedTab = .tools
                        },
                        onOpenConvert: { convertId in
                            pendingConvertDeepLink = convertId
                            selectedTab = .convert
                        }
                    )
                        .environmentObject(documentManager)
                        .tabItem {
                            Image(systemName: "magnifyingglass")
                            Text("Search")
                        }
                        .tag(AppTab.search)
                }
                .tint(Color("Primary"))
                .accentColor(Color("Primary"))
                .legacyTransparentTabBar()
            }
        }
        .onChange(of: selectedTab) { newValue in
            if newValue != .search {
                lastNonSearchTab = newValue
            }
        }
    }

    // MARK: - Theme

    private func applyUserInterfaceStyle() {
        let style: UIUserInterfaceStyle
        switch appTheme {
        case .system:
            style = .unspecified
        case .light:
            style = .light
        case .dark:
            style = .dark
        }

        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                window.overrideUserInterfaceStyle = style
            }
        }
    }

    // MARK: - Startup Loading

    private func finishInitialStartupLoadingIfNeeded() {
        guard !hasPassedStartupGate else { return }
        hasPassedStartupGate = true
        // Cover the documents before the launch screen fades, then ask for Face ID.
        let needsLock = hasCompletedOnboarding || authService.isGuestMode
        if needsLock {
            lockManager.coverIfNeeded()
            hasCheckedLaunchLock = lockManager.isLocked
        }

        withAnimation(.easeOut(duration: 0.2)) {
            isInitialStartupLoadingVisible = false
        }
        lockManager.locksOnReturn = {
            UserDefaults.standard.bool(forKey: "hasCompletedOnboarding") || AuthService.shared.isGuestMode
        }

        // Wait for the loading screen animation to finish before triggering the
        // lock prompt — prevents Face ID from appearing while the logo is still visible,
        // and ensures only one lock attempt fires regardless of how many observers
        // call this function simultaneously.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            // Don't trigger lock while the onboarding flow is still active —
            // the user may have just authenticated Face ID to enable it.
            guard needsLock else { return }
            self.lockManager.promptForUnlock()
        }
    }

    // MARK: - Operation Loading

    private func completeSignIn(uid: String) {
        // Still true from the last launch means the session was restored, not just signed in to.
        let isRestoredSession = hasCompletedOnboarding
        lockManager.configure(userID: uid)
        if isRestoredSession && hasPassedStartupGate && !hasCheckedLaunchLock {
            hasCheckedLaunchLock = true
            lockManager.lockNow()
        }
        documentManager.configureForUser(uid)
        hasCompletedOnboarding = UserDefaults.standard.bool(forKey: "hasCompletedOnboarding_\(uid)")
        summaryCoordinator.catchUp()
    }

    /// Guests keep their passcode, so signing out and back in as a guest is no way around it.
    private func startGuestSession() {
        lockManager.configure(userID: "")
        if hasPassedStartupGate { lockManager.lockNow() }
        documentManager.configureForUser(DocumentManager.guestUserID)
        summaryCoordinator.catchUp()
    }

    private func closeOpenDocuments() {
        previewItem = nil
        summaryDocument = nil
        summaryCoordinator.clearQueue()
    }

    private func updateOperationLoadingVisibility() {
        operationLoadingVisibilityToken += 1
        let token = operationLoadingVisibilityToken

        if operationLoadingCount <= 0 {
            if isOperationLoadingShowingSuccess {
                return
            }
            withAnimation(.easeOut(duration: 0.12)) {
                isOperationLoadingVisible = false
            }
            return
        }

        Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            await MainActor.run {
                guard operationLoadingVisibilityToken == token else { return }
                guard operationLoadingCount > 0 else { return }
                withAnimation(.easeIn(duration: 0.15)) {
                    isOperationLoadingVisible = true
                }
            }
        }
    }
}
