import Observation
import SwiftUI

/// Holds live microphone levels separately so 12Hz level updates only redraw the waveform, not the whole sheet.
@MainActor
@Observable
final class AudioMeter {
    var levels: [Float] = Array(repeating: 0, count: 28)

    func push(_ value: Float) {
        levels.removeFirst()
        levels.append(value)
    }
}

/// Talk (or type) through everything on your mind; Agenda splits it into to-dos and sorts them.
struct BrainDumpView: View {
    let startListening: Bool

    @Environment(\.dismiss) private var dismiss
    @State private var listening = false
    @State private var text = ""
    /// What was already there when listening (re)started, so talking again adds to it rather than wiping it.
    @State private var spokenPrefix = ""
    @State private var problem: String?
    @State private var transcriber = LiveTranscriber()
    @State private var meter = AudioMeter()
    @FocusState private var typing: Bool
    /// Handed over or turned down, so late words from the microphone aren't kept as a draft.
    @State private var finished = false
    /// "Sort it" was tapped and the last words are still coming in.
    @State private var finishing = false
    @State private var draftSaved = Date.distantPast

    /// Cached live-preview state, recomputed off the main thread at most every ~0.3s.
    @State private var readings: [QuickParse.Reading] = []
    @State private var highlightedText = AttributedString()
    @State private var highlightedSourceText = ""
    @State private var hasNonEmptyText = false
    @State private var quickAddEligible = true
    @State private var previewTask: Task<Void, Never>?
    @State private var previewRunID = 0
    @State private var lastPreviewRun: ContinuousClock.Instant?

    /// A short single line is added straight away; anything longer goes through the sorter.
    private var isQuickAdd: Bool { !listening && quickAddEligible }

    private var displayedTranscript: AttributedString {
        if highlightedSourceText == text {
            return highlightedText
        }
        if !highlightedSourceText.isEmpty, text.hasPrefix(highlightedSourceText) {
            return highlightedText + AttributedString(text.dropFirst(highlightedSourceText.count))
        }
        return AttributedString(text)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                if listening {
                    listeningView
                } else {
                    typingView
                }
                if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .navigationTitle(listening ? "Listening" : "Brain dump")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") {
                        dropDraft()
                        let t = transcriber
                        t.stopImmediately()
                        Task { await t.cancel() }
                        dismiss()
                    }
                }
            }
        }
        .interactiveDismissDisabled(finishing)
        .onChange(of: text) {
            keepDraft()
            updateDerivedTextState()
            schedulePreviewUpdate()
        }
        .onDisappear {
            if !Demo.isOn { Router.shared.saveWaiting() }
            previewRunID += 1
            previewTask?.cancel()
            previewTask = nil
            transcriber.onUpdate = nil
            transcriber.onLevel = nil
            listening = false
            let t = transcriber
            t.stopImmediately()
            Task { await t.cancel() }
        }
        .task {
            let meter = self.meter
            // Swiped away or closed before it was sorted: carry on from there.
            if !Demo.isOn, text.isEmpty { text = Router.shared.draft }
            transcriber.onUpdate = { words in
                text = spokenPrefix.isEmpty ? words : (words.isEmpty ? spokenPrefix : spokenPrefix + " " + words)
            }
            transcriber.onLevel = { [weak meter] value in
                Task { @MainActor in
                    meter?.push(value)
                }
            }
            if startListening && !Demo.isOn { await startListeningNow() }
            else if Demo.isOn && startListening {
                listening = true
                text = Demo.dumpText
                meter.levels = (0..<28).map { i in Float(0.25 + 0.6 * abs(sin(Double(i) * 0.7))) }
                updateDerivedTextState()
                schedulePreviewUpdate(immediate: true)
            } else {
                typing = true
            }
        }
    }

    /// Keeps the words as they come (on disk every couple of seconds), in case Agenda is closed.
    private func keepDraft() {
        guard !finished, !Demo.isOn else { return }
        Router.shared.draft = text
        guard Date().timeIntervalSince(draftSaved) > 2 else { return }
        draftSaved = Date()
        Router.shared.saveWaiting()
    }

    private func dropDraft() {
        finished = true
        guard !Demo.isOn else { return }
        Router.shared.draft = ""
        Router.shared.saveWaiting()
    }

    private func updateDerivedTextState() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        hasNonEmptyText = !trimmed.isEmpty
        quickAddEligible = !text.contains("\n") && text.split(whereSeparator: \.isWhitespace).count <= 12
            && !Sorter.needsSorting(text)
    }

    private func schedulePreviewUpdate(immediate: Bool = false) {
        let current = text
        if current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            previewRunID += 1
            previewTask?.cancel()
            previewTask = nil
            readings = []
            highlightedText = AttributedString()
            highlightedSourceText = ""
            lastPreviewRun = nil
            return
        }
        if immediate {
            previewRunID += 1
            previewTask?.cancel()
            previewTask = nil
        } else if previewTask != nil {
            // A throttled or in-flight update is already scheduled and will pick up the latest text.
            return
        }

        previewRunID += 1
        let runID = previewRunID
        previewTask = Task {
            defer {
                if previewRunID == runID { previewTask = nil }
            }
            let throttle: Duration = .milliseconds(300)
            var forceImmediate = immediate

            while !Task.isCancelled {
                if !forceImmediate, let last = lastPreviewRun {
                    let elapsed = last.duration(to: ContinuousClock.now)
                    if elapsed < throttle {
                        try? await Task.sleep(for: throttle - elapsed)
                        guard !Task.isCancelled else { return }
                    }
                }
                forceImmediate = false

                let snapshot = text
                guard !snapshot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    readings = []
                    highlightedText = AttributedString()
                    highlightedSourceText = ""
                    lastPreviewRun = nil
                    return
                }
                let categories = AgendaStore.shared.categories
                lastPreviewRun = ContinuousClock.now

                let (parsed, highlighted) = await Task.detached(priority: .userInitiated) {
                    let parsed = QuickParse.pieces(of: snapshot).compactMap {
                        QuickParse.read($0, categories: categories)
                    }
                    let highlighted = LivePreview.highlighted(snapshot, readings: parsed, categories: categories)
                    return (parsed, highlighted)
                }.value

                guard !Task.isCancelled else { return }
                readings = parsed
                highlightedText = highlighted
                highlightedSourceText = snapshot

                if text == snapshot {
                    return
                }
            }
        }
    }

    // MARK: - Listening

    private var listeningView: some View {
        VStack(spacing: 18) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if text.isEmpty {
                            Text("Go ahead: anything you're trying to remember. Say \"tonight\" or \"next Monday at 5\" for a time, and \"work list\" or \"hashtag home\" to file it.")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                        } else {
                            Text(displayedTranscript)
                                .font(.title3)
                                .contentTransition(.interpolate)
                            LivePreview(readings: readings)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .animation(.snappy(duration: 0.25), value: readings.count)
                    Color.clear.frame(height: 1).id("end")
                }
                .defaultScrollAnchor(.bottom)
                .onChange(of: text) { proxy.scrollTo("end", anchor: .bottom) }
            }
            .frame(maxHeight: .infinity)

            Waveform(meter: meter)
                .frame(height: 36)

            HStack(spacing: 14) {
                Button {
                    finishing = true
                    Task {
                        defer { finishing = false }
                        _ = await transcriber.stop()
                        listening = false
                        typing = true
                    }
                } label: {
                    Image(systemName: "keyboard")
                        .font(.title3)
                        .frame(width: 54, height: 54)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel("Stop and edit the words")
                .disabled(finishing)

                Button {
                    Task { await finishListening() }
                } label: {
                    Label("Sort it", systemImage: "wand.and.stars")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 54)
                }
                .buttonStyle(.glassProminent)
                .disabled(finishing || (text.isEmpty && !Demo.isOn))
            }
            .padding(.bottom, 8)
        }
    }

    private func startListeningNow() async {
        problem = nil
        spokenPrefix = text.trimmingCharacters(in: .whitespacesAndNewlines)
        listening = true
        transcriber.vocabulary = Sorter.vocabulary()
        if KeyStore.hasClaudeKey { Claude.warmUp() }
        do {
            try await transcriber.start()
        } catch is CancellationError {
            listening = false
        } catch {
            listening = false
            typing = true
            problem = (error as? LocalizedError)?.errorDescription ?? "The microphone couldn't start."
        }
    }

    private func finishListening() async {
        guard !finishing, !finished else { return }
        finishing = true
        defer { finishing = false }
        let heard = Demo.isOn ? text : await transcriber.stop()
        // Cancelled while the last words came in.
        guard !finished else { return }
        listening = false
        let words = (Demo.isOn || spokenPrefix.isEmpty) ? heard
            : (heard.isEmpty ? spokenPrefix : spokenPrefix + " " + heard)
        let final = (words.isEmpty ? text : words).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !final.isEmpty else { return }
        // One short thing ("respond to John tonight") is added straight away; a ramble gets sorted.
        let sentences = QuickParse.expandShorthand(final).split(whereSeparator: { ".!?\n".contains($0) }).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        if !Demo.isOn, final.split(whereSeparator: \.isWhitespace).count <= 14, sentences.count <= 1,
           !final.lowercased().contains(" and also "), !Sorter.needsSorting(final),
           let item = Sorter.quickAdd(final, source: .voice) {
            dropDraft()
            Router.shared.showAdded(item)
            dismiss()
            return
        }
        finished = true
        Router.shared.sort(final, source: .voice)
    }

    // MARK: - Typing

    private var typingView: some View {
        VStack(spacing: 14) {
            TextField("Type a to-do, or everything on your mind…", text: $text, axis: .vertical)
                .font(.title3)
                .lineLimit(3...12)
                .focused($typing)
                .padding(14)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 16))
                .submitLabel(.return)

            if !hasNonEmptyText {
                Text("Try \"Respond to John TN\" or \"Call the bank next Mon at 5pm #money\". Name a list (#work, \"home list\") to file it; otherwise it goes in Unsorted.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    LivePreview(readings: readings)
                        .animation(.snappy(duration: 0.25), value: readings.count)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: .infinity, alignment: .top)
            }

            HStack(spacing: 14) {
                Button {
                    Task { await startListeningNow() }
                } label: {
                    Image(systemName: "mic.fill")
                        .font(.title3)
                        .frame(width: 54, height: 54)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel("Talk instead")

                Button {
                    submitTyped()
                } label: {
                    Label(isQuickAdd ? "Add" : "Sort it", systemImage: isQuickAdd ? "plus" : "wand.and.stars")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 54)
                }
                .buttonStyle(.glassProminent)
                .disabled(!hasNonEmptyText)
            }
            .padding(.bottom, 8)
        }
    }

    private func submitTyped() {
        guard !finished else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let quick = !listening && trimmed.split(whereSeparator: \.isWhitespace).count <= 12 && !trimmed.contains("\n")
            && !Sorter.needsSorting(trimmed)
        if quick, let item = Sorter.quickAdd(trimmed) {
            dropDraft()
            Router.shared.showAdded(item)
            text = ""
            dismiss()
        } else {
            finished = true
            Router.shared.sort(trimmed, source: .typed)
        }
    }
}

/// The to-dos Agenda can see in what the owner is saying or typing, with the day, list and tags it picked up.
struct LivePreview: View {
    let readings: [QuickParse.Reading]

    var body: some View {
        let categories = AgendaStore.shared.categories
        let fallback = categories.first(where: \.isInbox) ?? categories.first ?? Category.inbox
        let categoriesByID = Dictionary(categories.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(readings.enumerated()), id: \.offset) { _, reading in
                row(reading, list: categoriesByID[reading.item.categoryID] ?? fallback)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }

    private func row(_ reading: QuickParse.Reading, list: Category) -> some View {
        let item = reading.item
        return VStack(alignment: .leading, spacing: 6) {
            Text(item.title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(2)
            HStack(spacing: 6) {
                if let due = item.due {
                    Chip(text: DateWords.short(due, hasTime: item.hasTime), symbol: item.hasTime ? "clock" : "calendar", tint: .red)
                }
                Chip(text: list.name, symbol: list.symbol, tint: list.isInbox ? .secondary : list.tint)
                ForEach(item.tagList, id: \.self) { tag in
                    Text("#\(tag)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.purple)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    /// The words as heard, with days and times, lists and tags picked out in colour.
    nonisolated static func highlighted(_ text: String, readings: [QuickParse.Reading], categories: [Category]) -> AttributedString {
        var result = AttributedString(text)
        var searchFrom = result.startIndex
        func mark(_ phrase: String, _ colour: Color) {
            let phrase = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !phrase.isEmpty else { return }
            let range = result[searchFrom...].range(of: phrase, options: .caseInsensitive)
                ?? result.range(of: phrase, options: .caseInsensitive)
            guard let range else { return }
            result[range].foregroundColor = colour
            result[range].backgroundColor = colour.opacity(0.14)
        }
        let fallback = categories.first(where: \.isInbox) ?? categories.first ?? Category.inbox
        let categoriesByID = Dictionary(categories.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for reading in readings {
            let list = categoriesByID[reading.item.categoryID] ?? fallback
            reading.whenPhrases.forEach { mark($0, .red) }
            reading.listPhrases.forEach { mark($0, list.tint) }
            reading.tagPhrases.forEach { mark($0, .purple) }
            // Later pieces are further along, so keep searching forward.
            if let first = reading.item.title.split(separator: " ").first,
               let range = result[searchFrom...].range(of: String(first), options: .caseInsensitive) {
                searchFrom = range.upperBound
            }
        }
        return result
    }
}

struct Waveform: View {
    let meter: AudioMeter

    var body: some View {
        let levels = meter.levels
        HStack(alignment: .center, spacing: 4) {
            ForEach(levels.indices, id: \.self) { index in
                Capsule()
                    .fill(Color.accentColor.gradient)
                    .frame(width: 4, height: max(4, CGFloat(levels[index]) * 36))
            }
        }
        .animation(.easeOut(duration: 0.12), value: levels)
        .frame(maxWidth: .infinity)
    }
}
