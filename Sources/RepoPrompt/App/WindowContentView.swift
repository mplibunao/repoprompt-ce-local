//
//  WindowContentView.swift
//  RepoPrompt
//
//  Created by Eric Provencher on 2025-03-24.
//

import SwiftUI

/// This view holds exactly one @StateObject WindowState, meaning
/// each new Window/Scene gets its own WindowState.
struct WindowContentView: View {
    @EnvironmentObject var versionManager: VersionManager
    @EnvironmentObject var windowStatesManager: WindowStatesManager
    @EnvironmentObject var sparkleManager: SparkleUpdaterManager
    @Environment(\.openWindow) private var openWindow

    /// The WindowState itself (your big manager of fileManager, promptManager, etc.)
    @StateObject private var windowState = WindowState(
        domainRuntime: AppDomainRuntimeComposition.shared.runtime
    )

    var body: some View {
        VStack(spacing: 0) {
            ContentView(windowState: windowState)
                .safeAreaInset(edge: .top) { GlobalSettingsPersistenceBlockBanner(allowsSessionDismissal: true) }
            // The split view's columns don't make room for an inset around them, so this banner has its own row.
            ReadOnlyWorkspaceBanner(manager: windowState.workspaceManager)
        }
        .debugBuildWindowEdge()
        .environmentObject(windowState) // If your subviews need it
        .environment(\.windowIsPresentationVisible, windowState.isPresentationVisible)
        .environmentObject(sparkleManager)
        .environmentObject(versionManager) // Pass versionManager to ContentView
        #if DEBUG
            .environment(\.agentTranscriptProbeWindowID, windowState.windowID)
        #endif
            // Let SwiftUI own the window title. Without this, the scene re-applies the
            // default app-name title over the workspace name whenever it refreshes the
            // window chrome (visible in both window titles and native tab names).
            .navigationTitle(windowState.displayedWindowTitle)
            .removingSystemToolbarTitle()
            .background(
                WindowAccessor { newWindow in
                    // IMPORTANT: do not mutate SwiftUI @State here.
                    // Attach is internally guarded and safe even if called multiple times.
                    windowState.attachWindow(newWindow)
                }
            )
            // Once the view appears, register it with WindowStatesManager
            .onAppear {
                windowStatesManager.registerWindowState(windowState)

                // Install the openWindow action into AppWindowOpener for programmatic window creation
                AppWindowOpener.shared.install {
                    openWindow(id: "main")
                }
            }
            // Cleanup if the window goes away
            .onDisappear {
                SettingsWindowCoordinator.shared.closeIfTargeting(windowState)

                // Stop focus/title side-effects early to avoid SwiftUI observation crashes during teardown.
                windowState.beginClose()

                // Save the current workspace state before closing, but avoid extra teardown work
                // or publish-heavy persistence once app termination has begun.
                if !windowStatesManager.isTerminating {
                    windowState.workspaceManager.pollAndSaveState()
                }

                guard !windowStatesManager.isTerminating else {
                    windowState.aiQueriesService.cancelQuery()
                    windowState.mcpServer.stopServiceObservation()
                    return
                }

                windowStatesManager.unregisterWindowState(windowState)
                Task { await windowState.tearDown() }
            }
            // Example sheets or popups
            .sheet(isPresented: $versionManager.shouldShowWelcomeView) {
                WelcomeView(isPresented: $versionManager.shouldShowWelcomeView, versionManager: versionManager)
            }
            .sheet(isPresented: $versionManager.shouldShowVersionPopup) {
                VersionPopupView(isPresented: $versionManager.shouldShowVersionPopup)
            }
    }
}

private struct ReadOnlyWorkspaceBanner: View {
    @ObservedObject var manager: WorkspaceManagerViewModel

    var body: some View {
        if let warning = manager.readOnlyWorkspaceWarning {
            Label {
                Text(warning).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            .font(.callout)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.orange.opacity(0.12))
        }
    }
}

private extension View {
    @ViewBuilder
    func removingSystemToolbarTitle() -> some View {
        if #available(macOS 15.0, *) {
            toolbar(removing: .title)
        } else {
            self
        }
    }
}
