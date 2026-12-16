import SwiftUI
import UniformTypeIdentifiers

@main struct ScholarApp: App {
    @StateObject private var library = Library()
    var body: some Scene { WindowGroup { Home().environmentObject(library).tint(.indigo) } }
}
struct Home: View {
    @EnvironmentObject var library: Library
    @State private var query = ""
    @State private var title = ""
    @State private var subject = ""
    @State private var creating = false
    @State private var path: [UUID] = []
    var filtered: [Lecture] {
        library.items.filter { x in query.isEmpty || (x.title + " " + x.subject + " " + x.segments.map { $0.french + " " + $0.english }.joined(separator: " ")).localizedCaseInsensitiveContains(query) }
    }
    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 14) {
                        Label("YOUR PRIVATE STUDY SPACE", systemImage: "graduationcap.fill").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Text("Understand. Retain. Master.").font(.title.bold())
                        Text("Capture French lectures and study them in English.").foregroundStyle(.secondary)
                        Button { creating = true } label: { Label("New lecture", systemImage: "mic.fill").frame(maxWidth: .infinity).padding(6) }.buttonStyle(.borderedProminent).disabled(!library.storageHealthy)
                    }.padding(.vertical, 12)
                }
                if let id = library.activeID {
                    Section {
                        NavigationLink(value: id) { Label("Recording in progress", systemImage: "waveform").foregroundStyle(.red) }
                        Button("Stop recording", role: .destructive) { library.stop() }
                    }
                }
                Section("Library · \(library.items.count)") {
                    if filtered.isEmpty { ContentUnavailableView("No lectures yet", systemImage: "books.vertical", description: Text("Record or import audio to begin.")) }
                    ForEach(filtered) { lecture in
                        NavigationLink(value: lecture.id) {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(lecture.title).font(.headline)
                                Text(lecture.subject.isEmpty ? "General" : lecture.subject).font(.subheadline).foregroundStyle(.secondary)
                                HStack {
                                    Text(lecture.date, style: .date)
                                    Spacer()
                                    Text(lecture.translationComplete ? "Translated" : lecture.transcriptComplete ? "Transcribed" : lecture.segments.isEmpty ? "Unprocessed" : "Partial transcript")
                                }.font(.caption).foregroundStyle(.secondary)
                            }.padding(.vertical, 5)
                        }
                    }
                }
                Section("Privacy & backup") {
                    Text("Processing stays on your device. Record only with permission. Export audio and notes to Files or iCloud before uninstalling.").font(.footnote).foregroundStyle(.secondary)
                }
            }.navigationTitle("Scholar").searchable(text: $query).navigationDestination(for: UUID.self) { Detail(id: $0) }
            .toolbar { ToolbarItem(placement: .primaryAction) { Button { creating = true } label: { Image(systemName: "plus.circle.fill") }.disabled(!library.storageHealthy) } }
            .sheet(isPresented: $creating) {
                NavigationStack {
                    Form { TextField("Lecture title", text: $title); TextField("Subject", text: $subject) }
                    .navigationTitle("New lecture").toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { creating = false } }
                        ToolbarItem(placement: .confirmationAction) { Button("Create") { if let id = library.add(title: title, subject: subject) { creating = false; title = ""; subject = ""; path.append(id) } } }
                    }
                }.presentationDetents([.medium])
            }
            .alert("Scholar", isPresented: Binding(get: { !library.message.isEmpty }, set: { if !$0 { library.message = "" } })) { Button("OK") { library.message = "" } } message: { Text(library.message) }
        }
    }
}
struct Detail: View {
    @EnvironmentObject var library: Library
    let id: UUID
    @State private var tab = 0
    @State private var importing = false
    @State private var expanded: Set<UUID> = []
    @State private var showAnswer: Set<UUID> = []
    private func stamp(_ t: Double) -> String { String(format: "%02d:%02d", Int(t)/60, Int(t)%60) }
    var body: some View {
        if let lecture = library.item(id) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text(lecture.subject.isEmpty ? "LECTURE" : lecture.subject.uppercased()).font(.caption.bold()).foregroundStyle(.indigo)
                    Text(lecture.title).font(.largeTitle.bold())
                    audioCard(lecture)
                    if library.busy {
                        HStack { ProgressView(); Text(library.progress.isEmpty ? "Preparing…" : library.progress); Spacer(); Button("Pause") { library.cancel() } }.font(.subheadline)
                    }
                    Picker("Study view", selection: $tab) { Text("French").tag(0); Text("English").tag(1); Text("Review").tag(2) }.pickerStyle(.segmented)
                    if tab == 1 {
                        Button { Task { await library.translate(id) } } label: { Label("Translate offline", systemImage: "globe") }.buttonStyle(.borderedProminent).disabled(library.busy || library.activeID != nil || lecture.segments.isEmpty)
                    }
                    if tab == 2 {
                        Text("Active recall").font(.title2.bold())
                        Text("Explain each recorded excerpt in your own words. Reveal the source to check your answer. These are not generated factual summaries.").font(.footnote).foregroundStyle(.secondary)
                        ProgressView(value: Double(lecture.reviewed.count), total: Double(max(1,lecture.segments.count)))
                        Text("\(lecture.reviewed.count) / \(lecture.segments.count) reviewed").font(.caption)
                    }
                    ForEach(lecture.segments) { segment in
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Button { library.play(id, at: segment.start) } label: { Label(stamp(segment.start), systemImage: "play.circle") }.disabled(library.activeID != nil)
                                Spacer()
                                if tab != 2 { Button(expanded.contains(segment.id) ? "Done" : "Edit") { if expanded.contains(segment.id) { expanded.remove(segment.id) } else { expanded.insert(segment.id) } }.disabled(library.busy || !library.storageHealthy) }
                            }.font(.caption.weight(.semibold))
                            if tab == 2 {
                                Text("Recall the main idea from this lecture interval.").font(.headline)
                                Button(showAnswer.contains(segment.id) ? "Hide source" : "Reveal source") { if showAnswer.contains(segment.id) { showAnswer.remove(segment.id) } else { showAnswer.insert(segment.id) } }
                                if showAnswer.contains(segment.id) { Text(segment.english.isEmpty ? segment.french : segment.english).textSelection(.enabled) }
                                Button(lecture.reviewed.contains(segment.id) ? "Reviewed ✓" : "Mark reviewed") { library.edit(id) { x in if x.reviewed.contains(segment.id) { x.reviewed.remove(segment.id) } else { x.reviewed.insert(segment.id) } } }.buttonStyle(.bordered)
                            } else if expanded.contains(segment.id) {
                                TextEditor(text: Binding(get: { let s = library.item(id)?.segments.first { $0.id == segment.id }; return tab == 0 ? s?.french ?? "" : s?.english ?? "" }, set: { value in library.edit(id) { x in if let i = x.segments.firstIndex(where: { $0.id == segment.id }) { if tab == 0 { x.segments[i].french = value; x.segments[i].english = ""; x.translationComplete = false } else { x.segments[i].english = value } } } })).frame(minHeight: 120).disabled(library.busy)
                            } else {
                                Text(tab == 0 ? (segment.french.isEmpty ? "No speech recognized" : segment.french) : (segment.english.isEmpty ? "Not translated" : segment.english)).textSelection(.enabled)
                            }
                        }.padding().frame(maxWidth: .infinity, alignment: .leading).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
                    }
                    if tab == 2 {
                        Text("Personal notes").font(.headline)
                        TextEditor(text: Binding(get: { library.item(id)?.notes ?? "" }, set: { value in library.edit(id) { $0.notes = value } })).frame(minHeight: 150).padding(6).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
                    }
                    ShareLink(item: library.exportText(id)) { Label("Export bilingual notes", systemImage: "square.and.arrow.up") }
                    if let url = library.audioURL(id), library.activeID == nil { ShareLink(item: url) { Label("Export original audio", systemImage: "waveform") } }
                }.padding()
            }.navigationTitle("Lecture").navigationBarTitleDisplayMode(.inline)
            .fileImporter(isPresented: $importing, allowedContentTypes: [.audio]) { result in
                switch result { case .success(let url): library.importAudio(url, id: id); case .failure(let error): library.message = error.localizedDescription }
            }
        } else { ContentUnavailableView("Lecture unavailable", systemImage: "doc") }
    }
    @ViewBuilder private func audioCard(_ lecture: Lecture) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(library.activeID == id ? "Recording · " + stamp(library.elapsed) : lecture.audio == nil ? "Capture lecture" : "Original audio retained", systemImage: "waveform").font(.headline)
            if library.activeID == id {
                ProgressView(value: Double(library.level)).tint(.red)
                Button("Stop & save", role: .destructive) { library.stop() }.buttonStyle(.borderedProminent)
                Text("Keep the app installed and avoid force-quitting while recording.").font(.caption)
            } else if lecture.audio == nil {
                HStack {
                    Button { Task { await library.start(id) } } label: { Label("Record", systemImage: "record.circle") }.buttonStyle(.borderedProminent)
                    Button("Import") { importing = true }.buttonStyle(.bordered)
                }.disabled(library.activeID != nil || library.busy || !library.storageHealthy)
            } else {
                HStack {
                    Button("Play") { library.play(id) }
                    Button("Pause") { library.pause() }
                    Spacer()
                    Button(lecture.transcriptComplete ? "Transcribed" : lecture.segments.isEmpty ? "Transcribe" : "Resume") { Task { await library.transcribe(id); tab = 0 } }.buttonStyle(.borderedProminent).disabled(library.busy || library.activeID != nil || lecture.transcriptComplete)
                }
                Text("Offline recognition · saved in 45-second intervals").font(.caption).foregroundStyle(.secondary)
            }
        }.padding().frame(maxWidth: .infinity, alignment: .leading).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 18))
    }
}
