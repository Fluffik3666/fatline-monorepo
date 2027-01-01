import AVFoundation
import PhotosUI
import SwiftUI

// What a chat's messages carry besides words: photos, voice messages and events, and the sheets that make them.

/// Records one voice message at a time: AAC, one channel, about 240 KB a minute.
@MainActor @Observable
final class VoiceRecorder {
    private(set) var recording = false
    @ObservationIgnored private var recorder: AVAudioRecorder?
    private static let file = URL.temporaryDirectory.appending(path: "chat-voice.m4a")

    var seconds: Double { recorder?.currentTime ?? 0 }

    static func clock(_ seconds: Double) -> String { String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60) }

    func start() async {
        guard !recording, await AVAudioApplication.requestRecordPermission() else { return }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .spokenAudio, options: [.defaultToSpeaker, .duckOthers])
            try AVAudioSession.sharedInstance().setActive(true)
            let made = try AVAudioRecorder(url: Self.file, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 24_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000,
            ])
            guard made.record(forDuration: ChatFile.maxSeconds + 1) else { return }
            recorder = made
            recording = true
        } catch { cancel() }
    }

    /// Stops, and gives what was said, or nil for less than half a second. The file itself goes.
    func finish() -> (Data, Double)? {
        let seconds = seconds
        recorder?.stop()
        let data = try? Data(contentsOf: Self.file)
        cancel()
        return data.flatMap { seconds >= 0.5 ? ($0, seconds) : nil }
    }

    func cancel() {
        guard recorder != nil || recording else { return }
        recorder?.stop()
        recorder = nil
        recording = false
        try? FileManager.default.removeItem(at: Self.file)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// Plays one voice message at a time, whichever bubble asked.
@MainActor @Observable
final class VoicePlayer: NSObject, AVAudioPlayerDelegate {
    static let shared = VoicePlayer()
    private(set) var playing: String?
    @ObservationIgnored private var player: AVAudioPlayer?

    var fraction: Double { player.map { $0.duration > 0 ? $0.currentTime / $0.duration : 0 } ?? 0 }

    func toggle(_ hash: String, _ data: Data?) {
        let again = playing == hash
        stop()
        guard !again, let data, let made = try? AVAudioPlayer(data: data) else { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try? AVAudioSession.sharedInstance().setActive(true)
        made.delegate = self
        guard made.play() else { return }
        player = made
        playing = hash
    }

    func stop() {
        player?.stop()
        player = nil
        playing = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            stop()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}

struct ChatVoice: View {
    let file: ChatFile
    @Environment(NetworkModel.self) private var model

    var body: some View {
        let player = VoicePlayer.shared, playing = player.playing == file.hash
        Button { player.toggle(file.hash, model.chats?.opened(file)) } label: {
            HStack(spacing: FatlineStyle.itemGap) {
                Image(systemName: playing ? "stop.fill" : "play.fill").font(FatlineStyle.rowGlyph)
                TimelineView(.periodic(from: .now, by: playing ? 0.1 : 3600)) { _ in
                    ProgressView(value: playing ? min(1, player.fraction) : 0).frame(width: FatlineStyle.attachmentSide).tint(.primary)
                }
                Text(verbatim: VoiceRecorder.clock(file.seconds ?? 0)).font(FatlineStyle.meta.monospacedDigit())
            }
            .frame(minHeight: FatlineStyle.compactButtonHeight)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(playing ? "Stop" : "Play") voice message, \(Int(file.seconds ?? 0)) seconds")
        .accessibilityIdentifier("chat-voice")
    }
}

struct ChatPhoto: View {
    let file: ChatFile
    var widest: CGFloat = 240
    let view: (ChatFile) -> Void

    @Environment(NetworkModel.self) private var model
    @State private var image: CGImage?

    private struct Load: Hashable { let hash: String; let arrived: Int }

    var body: some View {
        // As tall as it is, within three times its width either way, so the chat doesn't jump as it loads.
        let shape = min(3, max(1 / 3, CGFloat(file.width ?? 1) / CGFloat(max(1, file.height ?? 1))))
        Button { view(file) } label: {
            ZStack {
                FatlineStyle.outline.opacity(0.3)
                if let image { Image(decorative: image, scale: 1).resizable().scaledToFill() } else { ProgressView() }
            }
            .frame(width: shape >= 1 ? widest : widest * max(0.6, shape), height: shape >= 1 ? widest / shape : widest * max(0.6, shape) / shape)
            .clipShape(.rect(cornerRadius: FatlineStyle.cardRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(image == nil)
        .accessibilityLabel("Photo")
        .accessibilityIdentifier("chat-photo")
        .task(id: Load(hash: file.hash, arrived: image == nil ? model.chats?.arrived ?? 0 : 0)) {
            guard image == nil, let data = model.chats?.opened(file) else { return }
            image = await Task.detached { Self.decode(data, side: 900) }.value
        }
    }

    nonisolated static func decode(_ data: Data, side: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: side,
        ] as CFDictionary)
    }
}

extension ChatFile: Identifiable {}

struct ChatPhotoViewer: View {
    let file: ChatFile

    @Environment(NetworkModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var image: CGImage?
    @State private var zoom: CGFloat = 1
    @State private var saved = false
    @GestureState private var pinch: CGFloat = 1

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let image {
                    ScrollView([.horizontal, .vertical]) {
                        Image(decorative: image, scale: 1).resizable().scaledToFit()
                            .containerRelativeFrame([.horizontal, .vertical]) { length, _ in length * min(5, max(1, zoom * pinch)) }
                    }
                    .scrollIndicators(.hidden)
                    .gesture(MagnifyGesture().updating($pinch) { value, state, _ in state = value.magnification }
                        .onEnded { zoom = min(5, max(1, zoom * $0.magnification)) })
                    .onTapGesture(count: 2) { withAnimation { zoom = zoom > 1 ? 1 : 2.5 } }
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saved ? "Saved" : "Save", systemImage: saved ? "checkmark" : "square.and.arrow.down") {
                        guard let image else { return }
                        UIImageWriteToSavedPhotosAlbum(UIImage(cgImage: image), nil, nil, nil)
                        saved = true
                    }
                    .disabled(image == nil || saved)
                }
            }
        }
        .preferredColorScheme(.dark)
        .task {
            guard let data = model.chats?.opened(file) else { return }
            image = await Task.detached { ChatPhoto.decode(data, side: NetworkImage.maxSide) }.value
        }
    }
}

/// An event's card: what, when, where, who's in, and your answer.
struct ChatEvent: View {
    let line: ChatLine
    let you: UInt64
    let yours: Bool
    let answer: (String) -> Void

    @Environment(NetworkModel.self) private var model

    var body: some View {
        let answers = line.rsvps ?? [:]
        let at = Date(timeIntervalSince1970: TimeInterval(line.at ?? 0))
        VStack(alignment: .leading, spacing: FatlineStyle.itemGap) {
            Text(verbatim: line.text).font(FatlineStyle.bodyStrong)
            Label(at.formatted(.dateTime.weekday().day().month().hour().minute()), systemImage: "calendar").font(FatlineStyle.meta)
            if let place = line.place { Label { Text(verbatim: place) } icon: { Image(systemName: "mappin") }.font(FatlineStyle.meta) }
            ForEach([("yes", "Going"), ("maybe", "Maybe"), ("no", "Can’t")], id: \.0) { key, title in
                let people = answers.filter { $0.value == key }.keys.sorted()
                if !people.isEmpty { Text(verbatim: "\(title): \(PushNote.list(people.map { $0 == you ? "you" : model.handle(for: $0) }))").font(FatlineStyle.meta).opacity(0.8) }
            }
            if at > .now {
                HStack(spacing: FatlineStyle.itemGap) {
                    ForEach([("yes", "Yes"), ("maybe", "Maybe"), ("no", "No")], id: \.0) { key, title in
                        let chosen = answers[you] == key
                        Button { answer(key) } label: {
                            Text(title)
                                .font(FatlineStyle.metaStrong)
                                .foregroundStyle(chosen ? (yours ? FatlineStyle.action : FatlineStyle.actionInk) : (yours ? FatlineStyle.actionInk : FatlineStyle.ink))
                                .padding(.horizontal, FatlineStyle.groupGap)
                                .frame(minHeight: FatlineStyle.compactButtonHeight)
                                .background(chosen ? (yours ? FatlineStyle.actionInk : FatlineStyle.action) : .clear, in: .capsule)
                                .overlay { Capsule().strokeBorder(.primary.opacity(0.3)) }
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(chosen ? .isSelected : [])
                        .accessibilityIdentifier("event-\(key)")
                    }
                }
            }
        }
    }
}

struct NewEventView: View {
    let made: (String, Int64, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var place = ""
    @State private var at = Calendar.current.date(bySettingHour: 19, minute: 0, second: 0, of: .now.addingTimeInterval(86_400)) ?? .now

    var body: some View {
        NavigationStack {
            Form {
                TextField("What", text: $name, prompt: Text("Dinner")).accessibilityIdentifier("event-name")
                DatePicker("When", selection: $at, in: Date.now...)
                TextField("Where", text: $place, prompt: Text("Where (optional)"))
                Section {} footer: { Text("Everyone in the chat can answer. Whoever’s going gets a reminder an hour before, made on their own iPhone.") }
            }
            .fatlineForm()
            .navigationTitle("New event")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") {
                        made(String(name.prefix(ChatWords.maxEvent)), Int64(at.timeIntervalSince1970), String(place.prefix(ChatWords.maxEvent)))
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("event-send")
                }
            }
        }
    }
}

/// A chat's people, how long its messages last, and for a group, its name and picture. Anyone in it can change them.
struct ChatDetailsView: View {
    let id: String

    @Environment(NetworkModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var picked: PhotosPickerItem?
    @State private var viewing: ChatFile?

    var body: some View {
        let chats = model.chats, thread = chats?.thread(id)
        NavigationStack {
            Form {
                if let chats, let thread {
                    if thread.members.count > 2 {
                        Section("Group") {
                            HStack(spacing: FatlineStyle.groupGap) {
                                ChatPicture(thread: thread, you: chats.you)
                                PhotosPicker("Change picture", selection: $picked, matching: .images)
                            }
                            TextField("Name", text: $name).onSubmit { rename(thread) }.accessibilityIdentifier("group-name")
                        }
                    }
                    Section {
                        Picker("Disappearing messages", selection: Binding(get: { thread.timer ?? 0 }, set: { chats.setTimer($0, in: id) })) {
                            ForEach(ChatWords.timers, id: \.self) { Text(ChatTimer.title($0)).tag($0) }
                        }
                        .accessibilityIdentifier("chat-timer")
                    } footer: { Text("New messages go from every phone this long after they’re sent. Anyone can still screenshot or copy one first.") }
                    let photos = thread.lines.reversed().filter { $0.kind == .photo }.compactMap(\.file)
                    if !photos.isEmpty {
                        Section("Photos") {
                            ScrollView(.horizontal) {
                                LazyHStack(spacing: FatlineStyle.itemGap) {
                                    ForEach(photos) { ChatPhoto(file: $0, widest: FatlineStyle.avatarSize * 2) { viewing = $0 } }
                                }
                            }
                            .scrollIndicators(.hidden)
                        }
                    }
                    Section("People") {
                        ForEach(thread.members, id: \.self) { fid in
                            HStack(spacing: FatlineStyle.groupGap) {
                                ChatFace(fid: fid, size: FatlineStyle.activityAvatarSize)
                                Text(verbatim: fid == chats.you ? "You" : model.handle(for: fid))
                                Spacer()
                                if chats.isVerified(fid) { Image(systemName: "checkmark.shield.fill").foregroundStyle(FatlineStyle.mention).accessibilityLabel("Verified") }
                            }
                        }
                    }
                }
            }
            .fatlineForm()
            .navigationTitle("Chat settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        if let thread { rename(thread) }
                        dismiss()
                    }
                }
            }
        }
        .fullScreenCover(item: $viewing) { ChatPhotoViewer(file: $0) }
        .onAppear { name = thread?.name ?? "" }
        .onChange(of: picked) { _, item in
            guard let item else { return }
            Task {
                guard let data = try? await item.loadTransferable(type: Data.self),
                      let small = await Task.detached(operation: { Self.small(data) }).value, let thread = model.chats?.thread(id) else { return }
                model.chats?.name(id, thread.name ?? "", picture: small)
            }
        }
    }

    private func rename(_ thread: ChatThread) {
        guard thread.members.count > 2, name.trimmingCharacters(in: .whitespacesAndNewlines) != thread.name ?? "" else { return }
        model.chats?.name(id, name, picture: thread.picture)
    }

    /// A picture small enough to go inside a message, without where it was taken.
    nonisolated private static func small(_ data: Data) -> Data? {
        guard let image = ChatPhoto.decode(data, side: 160) else { return nil }
        for quality in [0.7, 0.5, 0.3, 0.1] {
            if let made = UIImage(cgImage: image).jpegData(compressionQuality: quality), made.count <= ChatWords.maxPicture { return made }
        }
        return nil
    }
}

extension View {
    /// A system form on the app's own paper, its rows a step up from it.
    func fatlineForm() -> some View {
        listRowBackground(FatlineStyle.quiet)
            .scrollContentBackground(.hidden)
            .background(FatlineStyle.paper.ignoresSafeArea())
            .foregroundStyle(FatlineStyle.ink)
    }
}
