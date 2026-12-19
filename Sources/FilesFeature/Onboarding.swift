import SwiftUI
import TetherCore
import L10n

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
                    Text(L("files.onboarding.welcome")).font(.system(size: 18, weight: .semibold)).foregroundStyle(Theme.text)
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
        case 0: return L("files.onboarding.step1")
        case 1: return L("files.onboarding.step2")
        default: return L("files.onboarding.step3")
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L("files.onboarding.permissionsIntro"))
                .font(Theme.body).foregroundStyle(Theme.text)
            bullet("photo.fill", L("files.onboarding.photos.title"), L("files.onboarding.photos.detail"))
            bullet("music.note", L("files.onboarding.music.title"), L("files.onboarding.music.detail"))
            bullet("person.crop.circle.fill", L("files.onboarding.contacts.title"), L("files.onboarding.contacts.detail"))
            bullet("calendar", L("files.onboarding.calendars.title"), L("files.onboarding.calendars.detail"))
            bullet("checklist", L("files.onboarding.reminders.title"), L("files.onboarding.reminders.detail"))
            bullet("network", L("files.onboarding.localNetwork.title"), L("files.onboarding.localNetwork.detail"))
            Text(L("files.onboarding.permissionsFooter"))
                .font(Theme.caption).foregroundStyle(Theme.secondary)
            HStack {
                Button(L("files.onboarding.notNow")) { step = 1 }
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
                        Text(working ? L("files.onboarding.asking") : L("files.onboarding.allowAccess"))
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
            Text(L("files.onboarding.locationsIntro"))
                .font(Theme.body).foregroundStyle(Theme.text)
            Text(L("files.onboarding.locationsTip"))
                .font(Theme.small).foregroundStyle(Theme.secondary)
            Button { model.addLocation() } label: {
                Label(L("files.onboarding.chooseLocations"), systemImage: "externaldrive.badge.plus")
            }
            .buttonStyle(.borderedProminent)
            if !model.locations.items.isEmpty {
                Text(L("files.onboarding.granted")).font(Theme.header).foregroundStyle(Theme.secondary).padding(.top, 4)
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
                Button(L("common.back")) { step = 0 }.buttonStyle(.bordered)
                Spacer()
                Button(L("common.continue")) { step = 2 }.buttonStyle(.borderedProminent)
            }
            .padding(.top, 8)
        }
        .padding(16)
    }

    private var preparing: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L("files.onboarding.indexingTitle"))
                .font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
            Text(L("files.onboarding.indexingIntro"))
                .font(Theme.body).foregroundStyle(Theme.secondary)
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: min(1, max(0, model.probe.fraction)))
                    .progressViewStyle(.linear)
                    .tint(Theme.accent)
                HStack {
                    Text(L("files.onboarding.indexingPercent", ["percent": String(Int((min(1, model.probe.fraction)) * 100))]))
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
                    Spacer()
                    Text(L("files.onboarding.indexingFolders", ["count": ByteFormat.grouped(Int64(model.probe.processed))]))
                        .font(Theme.caption).foregroundStyle(Theme.secondary)
                }
            }
            Text(L("files.onboarding.keepOpen"))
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
