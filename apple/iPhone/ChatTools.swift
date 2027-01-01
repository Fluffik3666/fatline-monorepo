import SwiftUI

// Polls, formatting, forwarding and more reactions for chats.

/// A message's words with **bold**, *italic*, ~~struck~~ and `code`, and its web addresses as links.
enum ChatText {
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    static func shown(_ text: String) -> AttributedString {
        var made = (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
        // Markdown can put any words over a link, such as a bank's over a thief's. Only an address you can read is one.
        for run in made.runs where run.link != nil || run.imageURL != nil { if run.link != nil || run.imageURL != nil { return linked(AttributedString(text)) } }
        made = linked(made)
        return made
    }

    private static func linked(_ text: AttributedString) -> AttributedString {
        var made = text
        let plain = String(made.characters)
        for match in detector?.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) ?? [] {
            guard let url = match.url, ["http", "https"].contains(url.scheme?.lowercased()), let range = Range(match.range, in: plain) else { continue }
            let start = made.index(made.startIndex, offsetByCharacters: plain.distance(from: plain.startIndex, to: range.lowerBound))
            let end = made.index(start, offsetByCharacters: plain.distance(from: range.lowerBound, to: range.upperBound))
            made[start..<end].link = url
            made[start..<end].underlineStyle = .single
        }
        return made
    }
}

/// A poll: each choice a bar as long as its share, with who picked it. A tap picks, and another takes it back.
struct ChatPoll: View {
    let line: ChatLine
    let you: UInt64
    let vote: (Int) -> Void

    @Environment(NetworkModel.self) private var model

    var body: some View {
        let votes = line.votes ?? [:], options = line.options ?? []
        let voters = votes.filter { !$0.value.isEmpty }.count
        VStack(alignment: .leading, spacing: FatlineStyle.itemGap) {
            Text(verbatim: line.text).font(FatlineStyle.bodyStrong).fixedSize(horizontal: false, vertical: true)
            ForEach(Array(options.enumerated()), id: \.offset) { index, option in
                let people = votes.filter { $0.value.contains(index) }.keys.sorted()
                let mine = people.contains(you)
                Button { vote(index) } label: {
                    HStack(spacing: FatlineStyle.itemGap) {
                        Image(systemName: mine ? "checkmark.circle.fill" : line.many == true ? "square" : "circle").font(FatlineStyle.meta)
                        Text(verbatim: option).font(mine ? FatlineStyle.metaStrong : FatlineStyle.meta).multilineTextAlignment(.leading)
                        Spacer(minLength: FatlineStyle.itemGap)
                        Text(verbatim: "\(people.count)").font(FatlineStyle.metaStrong.monospacedDigit())
                    }
                    .padding(.horizontal, FatlineStyle.itemGap)
                    .frame(maxWidth: .infinity, minHeight: FatlineStyle.pollBarHeight)
                    .background(alignment: .leading) {
                        GeometryReader { box in
                            RoundedRectangle(cornerRadius: FatlineStyle.cardRadius).fill(.primary.opacity(mine ? 0.22 : 0.12))
                                .frame(width: voters == 0 ? 0 : box.size.width * CGFloat(people.count) / CGFloat(voters))
                        }
                    }
                    .overlay { RoundedRectangle(cornerRadius: FatlineStyle.cardRadius).strokeBorder(.primary.opacity(0.2)) }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .animation(Platform.reduceMotion ? nil : FatlineStyle.pollFill, value: people.count)
                .accessibilityLabel("\(option), \(people.count) \(people.count == 1 ? "vote" : "votes")\(people.isEmpty ? "" : ": " + PushNote.list(people.map { $0 == you ? "you" : model.handle(for: $0) }))")
                .accessibilityAddTraits(mine ? .isSelected : [])
                .accessibilityIdentifier("poll-option-\(index)")
            }
            Text(verbatim: (voters == 0 ? "No votes yet" : "\(voters) voted") + (line.many == true ? " · Pick any" : "")).font(FatlineStyle.meta).opacity(0.8)
        }
        .frame(minWidth: 200)
    }
}

struct NewPollView: View {
    let made: (String, [String], Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var question = ""
    @State private var options = ["", ""]
    @State private var many = false

    private var filled: [String] { options.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty } }
    private var ready: Bool {
        ChatWords(kind: .poll, text: question.trimmingCharacters(in: .whitespacesAndNewlines), options: filled, many: many).isSound
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Ask something", text: $question).accessibilityIdentifier("poll-question")
                Section("Choices") {
                    ForEach(options.indices, id: \.self) { index in
                        TextField("Choice \(index + 1)", text: $options[index]).accessibilityIdentifier("poll-choice-\(index)")
                    }
                    if options.count < ChatWords.maxOptions { Button("Add a choice", systemImage: "plus") { options.append("") } }
                }
                Section { Toggle("Pick more than one", isOn: $many) } footer: {
                    Text("Everyone in the chat can vote and sees who picked what. Choices can’t change once it’s sent.")
                }
            }
            .fatlineForm()
            .navigationTitle("New poll")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") {
                        made(question, filled, many)
                        dismiss()
                    }
                    .disabled(!ready)
                    .accessibilityIdentifier("poll-send")
                }
            }
        }
    }
}

/// Another of your chats, to say a message again in.
struct ForwardView: View {
    let picked: (String) -> Void

    @Environment(NetworkModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(model.chats?.threads ?? []) { thread in
                Button {
                    picked(thread.id)
                    model.toast = "Forwarded"
                    dismiss()
                } label: {
                    HStack(spacing: FatlineStyle.groupGap) {
                        ChatPicture(thread: thread, you: model.chats?.you ?? 0, size: FatlineStyle.activityAvatarSize)
                        Text(verbatim: model.chatTitle(thread)).lineLimit(1)
                    }
                }
            }
            .fatlineForm()
            .navigationTitle("Forward to")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}

struct EmojiPicker: View {
    let picked: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    private static let all = Array("❤️🧡💛💚💙💜🖤🤍😂🤣😅😊😍🥰😘😎🤩🥳🤔🫡🙃😏😴🤯😳🥺😭😤😡🤬😱🤮👍👎👏🙌🙏💪🤝👀🧠💯🔥✨🎉🎂🎭🎬🎵☕️🍕🍺🍿💻🖥️⌨️🖨️🔌🔋🔧⚡️🚀✈️☄️🛰️🐛✅❌❓❗️")

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: FatlineStyle.buttonHitHeight))]) {
                ForEach(Self.all, id: \.self) { emoji in
                    Button {
                        picked(String(emoji))
                        dismiss()
                    } label: { Text(String(emoji)).font(.title).frame(minWidth: FatlineStyle.buttonHitHeight, minHeight: FatlineStyle.buttonHitHeight) }
                        .buttonStyle(.plain)
                }
            }
            .padding(FatlineStyle.gutter)
        }
        .background(FatlineStyle.paper.ignoresSafeArea())
        .presentationDetents([.medium, .large])
    }
}
