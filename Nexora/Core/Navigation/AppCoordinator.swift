import SwiftUI

enum AppTab: String, Hashable, CaseIterable {
    case home
    case muscuLog
    case chill
    case settings

    var title: String {
        switch self {
        case .home: "Accueil"
        case .muscuLog: "MuscuLog"
        case .chill: "Chill"
        case .settings: "Réglages"
        }
    }

    var systemImage: String {
        switch self {
        case .home: "house.fill"
        case .muscuLog: "dumbbell.fill"
        case .chill: "wind"
        case .settings: "gearshape.fill"
        }
    }
}

struct AppCoordinator: View {
    @State private var selectedTab: AppTab = .home
    
    var body: some View {
        TabView(selection: $selectedTab) {
            ForEach(AppTab.allCases, id: \.self) { tab in
                tabContent(for: tab)
                    .tabItem {
                        Label(tab.title, systemImage: tab.systemImage)
                    }
                    .tag(tab)
            }
        }
        .tint(.accentColor)
    }

    @ViewBuilder
    private func tabContent(for tab: AppTab) -> some View {
        switch tab {
        case .home:
            NexoraHomeView()
        case .muscuLog:
            MuscuLogTabView()
        case .chill:
            NavigationStack {
                ChillHomeView()
            }
        case .settings:
            NexoraSettingsView()
        }
    }
}

struct MuscuLogTabView: View {
    var body: some View {
        NavigationStack {
            MuscuLogContentView()
        }
    }
}

struct LogBookTabView: View {
    var body: some View {
        NavigationStack {
            LogBookView()
        }
    }
}

struct MuscuLogContentView: View {
    @State private var selectedSection: MuscuLogSection = .home
    
    enum MuscuLogSection: String, CaseIterable, Identifiable {
        case home = "Accueil"
        case history = "Historique"
        case progression = "Progression"
        case settings = "Réglages"
        
        var id: String { rawValue }
        
        var icon: String {
            switch self {
            case .home: return "house.fill"
            case .history: return "clock.fill"
            case .progression: return "chart.xyaxis.line"
            case .settings: return "gearshape.fill"
            }
        }
    }
    
    var body: some View {
        VStack(spacing: 0) {
            Picker("Section", selection: $selectedSection) {
                ForEach(MuscuLogSection.allCases) { section in
                    Label(section.rawValue, systemImage: section.icon)
                        .tag(section)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, NexoraSpacing.md)
            .padding(.vertical, NexoraSpacing.sm)
            .background(NexoraColors.groupedBackground)
            
            Group {
                switch selectedSection {
                case .home:
                    MuscuLogHomeContent()
                case .history:
                    MuscuLogHistoryContent()
                case .progression:
                    MuscuLogProgressionContent()
                case .settings:
                    MuscuLogSettingsContent()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle("MuscuLog")
        .navigationBarTitleDisplayMode(.large)
        .background(NexoraColors.groupedBackground)
    }
}