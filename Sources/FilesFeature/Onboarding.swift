import SwiftUI
import TetherCore

/// First launch: every permission once, the folder picker for the broad roots, then the full probe.
struct OnboardingView: View {
    @Environment(AppModel.self) private var model
    @State private var step = 0
    @State private var working = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                FileIcon(kind: .home, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Welcome to Tether Files").font(.system(size: 18, weight: .semibold)).foregroundStyle(Theme.text)
                    Text(subtitle).font(Theme.small).foregroundStyle(Theme.secondary)
                }
                Spacer()
            }
            .padding(16)
            Rectangle().fill(Theme.divider).frame(height: 1)
            ScrollView {
                switch step {
                case 0: permissions
                case 1: locations
                default: preparing
                }
            }
        }
        .background(Theme.content)
        .presentationDetents([.large])
    }

    private var subtitle: String {
        switch step {
        case 0: return "Step 1 of 3: access to your libraries"
        case 1: return "Step 2 of 3: locations"
        default: return "Step 3 of 3: indexing"
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Tether Files can show your photos, music, contacts, calendars and reminders as files. iOS asks once for each. Allow them now and the app just works afterward.")
                .font(Theme.body).foregroundStyle(Theme.text)
            bullet("photo.fill", "Photos", "Every photo and video, originals, metadata, export")
            bullet("music.note", "Media and Apple Music", "Your music library as files")
            bullet("person.crop.circle.fill", "Contacts", "Each contact as a vCard")
            bullet("calendar", "Calendars", "Each calendar as iCalendar files")
            bullet("checklist", "Reminders", "Each list as iCalendar files")
            bullet("network", "Local network", "Find file servers on your Wi-Fi")
            Text("You can change any of these later in Settings, or grant them one at a time from each section.")
                .font(Theme.caption).foregroundStyle(Theme.secondary)
            HStack {
                Button("Not now") { step = 1 }
                    .buttonStyle(.bordered)
                Spacer()
                Button {
                    Task {
                        working = true
                        await model.requestAllPermissions()
                        working = false
                        step = 1
                    }
                } label: {
                    HStack(spacing: 6) {
                        if working { ProgressView().controlSize(.small) }
                        Text(working ? "Asking..." : "Allow access")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(working)
            }
            .padding(.top, 8)
        }
        .padding(16)
    }

    private var locations: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("iOS does not let apps open folders like On My iPhone, iCloud Drive or a connected drive on their own. You pick them once in the system dialog and Tether Files remembers each one.")
                .font(Theme.body).foregroundStyle(Theme.text)
            Text("Tip: in the dialog, open the sidebar and pick the top of On My iPhone and iCloud Drive to grant all of each. You can add more later from the Locations pane.")
                .font(Theme.small).foregroundStyle(Theme.secondary)
            Button { model.addLocation() } label: {
                Label("Choose locations", systemImage: "externaldrive.badge.plus")
            }
            .buttonStyle(.borderedProminent)
            if !model.locations.items.isEmpty {
                Text("Granted").font(Theme.header).foregroundStyle(Theme.secondary).padding(.top, 4)
                ForEach(model.locations.items) { loc in
                    HStack(spacing: 8) {
                        FileIcon(kind: .drive, size: 18)
                        Text(loc.name).font(Theme.body).foregroundStyle(Theme.text)
                        Spacer()
                        Text(loc.path).font(Theme.caption).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.middle)
                    }
                }
            }
            HStack {
                Button("Back") { step = 0 }.buttonStyle(.bordered)
                Spacer()
                Button("Continue") { step = 2 }.buttonStyle(.borderedProminent)
            }
            .padding(.top, 8)
        }
        .padding(16)
    }

    private var preparing: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Indexing")
                .font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
            Text("Tether Files is indexing the file system once and caching the result, so folders open instantly afterward with the right enabled and blocked items. This can take a little while on the first launch.")
                .font(Theme.body).foregroundStyle(Theme.secondary)
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: min(1, max(0, model.probe.fraction)))
                    .progressViewStyle(.linear)
                    .tint(Theme.accent)
                HStack {
                    Text("\(Int((min(1, model.probe.fraction)) * 100))%")
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
                    Spacer()
                    Text("Indexing \(ByteFormat.grouped(Int64(model.probe.processed))) folders")
                        .font(Theme.caption).foregroundStyle(Theme.secondary)
                }
            }
            Text("Please keep Tether Files open until this finishes. It opens on its own when indexing is done.")
                .font(Theme.caption).foregroundStyle(Theme.secondary)
            Spacer(minLength: 20)
            HStack {
                Spacer()
                ProgressView().controlSize(.small)
            }
        }
        .padding(16)
        .onAppear {
            if !model.access.isComplete && !model.probe.running {
                model.runFullProbe { model.completeOnboarding() }
            }
        }
    }

    private func bullet(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 16)).foregroundStyle(Theme.accent).frame(width: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(Theme.body).foregroundStyle(Theme.text)
                Text(detail).font(Theme.caption).foregroundStyle(Theme.secondary)
            }
            Spacer()
        }
    }
}
