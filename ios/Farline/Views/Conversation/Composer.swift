// The composer card from the web: text on top, then attach, the model pill,
// dictation and send (or stop) underneath.
import AVFoundation
import Photos
import PhotosUI
import Speech
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct Composer<Models: View>: View {
  let placeholder: LocalizedStringKey
  let api: APIClient
  let running: Bool
  let modelLabel: String
  let effortLabel: LocalizedStringKey?
  @Binding var mode: PermissionMode
  @Binding var draft: String?
  let onSend: (Outgoing) async throws -> Void
  let onStop: () async -> Void
  @ViewBuilder let modelSheet: () -> Models

  @State private var text = ""
  @State private var attachments: [Attachment] = []
  @State private var photoItems: [PhotosPickerItem] = []
  @State private var showContext = ProcessInfo.processInfo.environment["FARLINE_SHEET"] == "context"
  @State private var pending: ContextSheet.Action?
  @State private var showCamera = false
  @State private var showPhotos = false
  @State private var showFiles = false
  @State private var showModels = ProcessInfo.processInfo.environment["FARLINE_SHEET"] == "models"
  @State private var sending = false
  @State private var sent = 0
  @State private var stops = 0
  @State private var error: String?
  @State private var dictation = Dictation()
  @FocusState private var focused: Bool

  struct Attachment: Identifiable {
    let id = UUID()
    var name: String
    var assetID: String?
    var preview: UIImage?
    // The size the sent message shows it at.
    var bubble: UIImage?
    var upload: Upload?
    var failed = false
  }

  private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
  private var uploading: Bool { attachments.contains { $0.upload == nil && !$0.failed } }
  private var canSend: Bool { (!trimmed.isEmpty || attachments.contains { $0.upload != nil }) && !uploading && !sending }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if let error = error ?? dictation.error {
        Text(error)
          .font(.ui(13.5))
          .foregroundStyle(Color.fRed)
          .padding(.horizontal, 11)
          .padding(.bottom, 8)
          .onTapGesture {
            self.error = nil
            dictation.error = nil
          }
      }
      if !attachments.isEmpty {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 8) {
            ForEach(attachments) { a in
              attachmentChip(a)
            }
          }
          .padding(.horizontal, 4)
          .padding(.bottom, 10)
        }
      }
      TextField("", text: $text, prompt: Text(placeholder).foregroundStyle(Color.text3), axis: .vertical)
        .font(.ui(16.5))
        .foregroundStyle(Color.text1)
        .lineLimit(1...10)
        .focused($focused)
        .padding(.horizontal, 11)
        .padding(.top, 2)
        .padding(.bottom, 12)

      HStack(spacing: 9) {
        // Attachments and permissions, in the "Add context" sheet.
        Button {
          showContext = true
        } label: {
          round("plus", size: 36, font: .ui(19, .light))
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel(Text("Add"))
        .sheet(isPresented: $showContext, onDismiss: runPending) {
          ContextSheet(
            attached: Set(attachments.compactMap(\.assetID)),
            mode: $mode,
            onToggle: toggle,
            onAction: { action in
              pending = action
              showContext = false
            }
          )
        }

        Button {
          showModels = true
        } label: {
          HStack(spacing: 5) {
            Text(verbatim: modelLabel)
              .foregroundStyle(Color.text1)
              .lineLimit(1)
            if let effortLabel {
              Text(effortLabel)
                .foregroundStyle(Color(light: 0x686866, dark: 0xA6A39B))
                .fixedSize()
            }
          }
          .font(.ui(14.5))
          .padding(.horizontal, 14)
          .frame(height: 36)
          .background(Color.fillGray, in: .capsule)
        }
        .buttonStyle(PressStyle())
        .sheet(isPresented: $showModels, content: modelSheet)

        Spacer(minLength: 0)

        Button {
          if dictation.on { dictation.stop() } else { dictation.start(after: text) }
        } label: {
          Image(systemName: "mic")
            .font(.ui(17))
            .foregroundStyle(dictation.on ? Color.white : Color.text1)
            .frame(width: 36, height: 36)
            .background(dictation.on ? Color.claude : Color.fillGray, in: .circle)
            .symbolEffect(.pulse, options: .repeat(.continuous), isActive: dictation.on)
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel(Text("Dictate"))

        if running && trimmed.isEmpty && attachments.isEmpty {
          Button {
            stops += 1
            Task { await onStop() }
          } label: {
            Image(systemName: "square.fill")
              .font(.ui(13))
              .foregroundStyle(Color.onInk)
              .frame(width: 38, height: 38)
              .background(Color.ink, in: .circle)
          }
          .buttonStyle(PressStyle())
          .accessibilityLabel(Text("Stop"))
          .transition(.scale.combined(with: .opacity))
        } else {
          Button(action: send) {
            Group {
              if sending {
                ProgressView().tint(.white)
              } else {
                Image(systemName: "arrow.up").font(.ui(17, .semibold))
              }
            }
            .foregroundStyle(.white)
            .frame(width: 38, height: 38)
            .background(canSend || sending ? Color.fOrange : Color.sendOff, in: .circle)
          }
          .buttonStyle(PressStyle())
          .disabled(!canSend)
          .accessibilityLabel(Text("Send"))
          .transition(.scale.combined(with: .opacity))
        }
      }
      .animation(.smooth(duration: 0.2), value: running && trimmed.isEmpty)
    }
    .padding(.top, 12)
    .padding(.horizontal, 9)
    .padding(.bottom, 8)
    .background(Color.composer, in: .rect(cornerRadius: 30))
    .overlay(RoundedRectangle(cornerRadius: 30).strokeBorder(Color.text1.opacity(0.07), lineWidth: 0.5))
    .shadow(color: .black.opacity(0.06), radius: 11, y: 6)
    .padding(.horizontal, 15)
    .frame(maxWidth: 760)
    .sensoryFeedback(.impact(weight: .light), trigger: sent)
    .sensoryFeedback(.impact(weight: .medium), trigger: stops)
    .sensoryFeedback(.start, trigger: dictation.on) { _, on in on }
    .sensoryFeedback(.stop, trigger: dictation.on) { was, on in was && !on }
    .fullScreenCover(isPresented: $showCamera) {
      CameraPicker { addImage($0) }.ignoresSafeArea()
    }
    .photosPicker(isPresented: $showPhotos, selection: $photoItems, maxSelectionCount: 6, matching: .images)
    .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
      if case .success(let urls) = result { addFiles(urls) }
    }
    .onChange(of: photoItems) { _, items in
      guard !items.isEmpty else { return }
      addPhotos(items)
      photoItems = []
    }
    .onChange(of: dictation.text) { _, heard in
      if let heard { text = heard }
    }
    .onChange(of: draft) { _, draft in
      if let draft {
        text = draft
        self.draft = nil
        focused = true
      }
    }
    .onDisappear { dictation.stop() }
  }

  private func round(_ symbol: String, size: CGFloat, font: Font) -> some View {
    Image(systemName: symbol)
      .font(font)
      .foregroundStyle(Color.text1)
      .frame(width: size, height: size)
      .background(Color.fillGray, in: .circle)
  }

  private func attachmentChip(_ a: Attachment) -> some View {
    ZStack(alignment: .topTrailing) {
      Group {
        if let image = a.preview {
          Image(uiImage: image).resizable().scaledToFill()
        } else {
          VStack(spacing: 4) {
            Image(systemName: "doc.text")
            Text(verbatim: a.name).font(.ui(11)).lineLimit(2)
          }
          .padding(6)
          .foregroundStyle(Color.text2)
        }
      }
      .frame(width: 64, height: 64)
      .background(Color.fillGray)
      .clipShape(.rect(cornerRadius: 14))
      .overlay {
        if a.upload == nil && !a.failed { ProgressView() }
        if a.failed { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.fRed) }
      }
      Button {
        withAnimation(.smooth(duration: 0.2)) { attachments.removeAll { $0.id == a.id } }
      } label: {
        Image(systemName: "xmark")
          .font(.ui(10, .bold))
          .foregroundStyle(.white)
          .frame(width: 20, height: 20)
          .background(Color.black.opacity(0.6), in: .circle)
          // A 20pt dot is hard to hit: the button is bigger than it looks.
          .frame(width: 36, height: 36)
          .contentShape(.rect)
      }
      .offset(x: 14, y: -14)
      .accessibilityLabel(Text("Remove"))
    }
    .padding(.top, 6)
  }

  // Opens what the context sheet asked for, once the sheet is gone.
  private func runPending() {
    guard let action = pending else { return }
    pending = nil
    switch action {
    case .camera: showCamera = true
    case .photos: showPhotos = true
    case .files: showFiles = true
    }
  }

  // A tap on a photo in the sheet's row attaches it; a second tap takes it back.
  private func toggle(_ asset: PHAsset) {
    let assetID = asset.localIdentifier
    if attachments.contains(where: { $0.assetID == assetID }) {
      attachments.removeAll { $0.assetID == assetID }
      return
    }
    let a = Attachment(name: "photo.jpg", assetID: assetID)
    attachments.append(a)
    Task {
      guard let data = await PhotoLibrary.data(for: asset), let image = UIImage(data: data) else {
        return mark(a.id, failed: true)
      }
      await attach(image, to: a.id)
    }
  }

  private func addPhotos(_ items: [PhotosPickerItem]) {
    for item in items {
      let a = Attachment(name: "photo.jpg")
      attachments.append(a)
      Task {
        guard let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) else {
          mark(a.id, failed: true)
          return
        }
        await attach(image, to: a.id)
      }
    }
  }

  private func addImage(_ image: UIImage) {
    let a = Attachment(name: "photo.jpg")
    attachments.append(a)
    Task { await attach(image, to: a.id) }
  }

  private func attach(_ image: UIImage, to id: UUID) async {
    // HEIC and friends become JPEG, which the agent can read. Encoding and
    // scaling a full-size photo drops frames, so it happens off the main thread.
    let bubbleSize = ImageStore.thumbnail
    let (jpeg, chip, bubble) = await Task.detached(priority: .userInitiated) { () -> (Data?, UIImage?, UIImage?) in
      guard let jpeg = image.jpegData(compressionQuality: 0.85) else { return (nil, nil, nil) }
      return (jpeg, Thumbnail.make(jpeg, maxPixel: 200), Thumbnail.make(jpeg, maxPixel: bubbleSize))
    }.value
    guard let jpeg else { return mark(id, failed: true) }
    update(id) {
      $0.preview = chip
      $0.bubble = bubble
    }
    await upload(id, data: jpeg, name: "photo-\(Int(Date().timeIntervalSince1970)).jpg", mime: "image/jpeg")
  }

  private func addFiles(_ urls: [URL]) {
    let bubbleSize = ImageStore.thumbnail
    for url in urls {
      let a = Attachment(name: url.lastPathComponent)
      attachments.append(a)
      let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
      Task {
        // Reading a big file shouldn't hold up the screen either.
        let (data, chip, bubble) = await Task.detached(priority: .userInitiated) { () -> (Data?, UIImage?, UIImage?) in
          let scoped = url.startAccessingSecurityScopedResource()
          defer { if scoped { url.stopAccessingSecurityScopedResource() } }
          guard let data = try? Data(contentsOf: url) else { return (nil, nil, nil) }
          guard mime.hasPrefix("image/") else { return (data, nil, nil) }
          return (data, Thumbnail.make(data, maxPixel: 200), Thumbnail.make(data, maxPixel: bubbleSize))
        }.value
        guard let data else { return mark(a.id, failed: true) }
        update(a.id) {
          $0.preview = chip
          $0.bubble = bubble
        }
        await upload(a.id, data: data, name: url.lastPathComponent, mime: mime)
      }
    }
  }

  private func upload(_ id: UUID, data: Data, name: String, mime: String) async {
    do {
      let up = try await api.upload(data, filename: name, mime: mime)
      update(id) { $0.upload = up }
    } catch {
      mark(id, failed: true)
      self.error = error.localizedDescription
    }
  }

  private func update(_ id: UUID, _ change: (inout Attachment) -> Void) {
    guard let i = attachments.firstIndex(where: { $0.id == id }) else { return }
    change(&attachments[i])
  }

  private func mark(_ id: UUID, failed: Bool) {
    update(id) { $0.failed = failed }
  }

  // The composer empties on the tap, not when the server answers: on a slow
  // link the text would sit there looking unsent. A failure puts it back.
  private func send() {
    guard canSend else { return }
    dictation.stop()
    let ready = attachments.filter { $0.upload != nil }
    let message = Outgoing(
      text: trimmed,
      uploads: ready.compactMap { $0.upload?.id },
      images: ready.compactMap { $0.upload?.isImage == true ? $0.bubble : nil },
      files: ready.compactMap { $0.upload?.isImage == true ? nil : $0.name }
    )
    // The server's copy of each photo is the one just picked: no download to wait for.
    for a in ready {
      if let up = a.upload, up.isImage, let bubble = a.bubble {
        ImageStore.shared.put(bubble, for: api.url("/api/uploads/\(up.id)"), maxPixel: ImageStore.thumbnail)
      }
    }
    let keptText = text
    let keptAttachments = attachments
    sending = true
    error = nil
    sent += 1
    text = ""
    attachments = []
    Task {
      defer { sending = false }
      do {
        try await onSend(message)
      } catch {
        // Back in the composer, ahead of anything typed since.
        text = text.isEmpty ? keptText : keptText + "\n" + text
        attachments = keptAttachments + attachments
        withAnimation { self.error = error.localizedDescription }
      }
    }
  }
}

extension PermissionMode {
  var title: LocalizedStringKey {
    switch self {
    case .default: "Ask every time"
    case .auto: "Auto"
    case .acceptEdits: "Accept edits"
    case .plan: "Plan only"
    case .bypassPermissions: "Allow everything"
    }
  }

  var symbol: String {
    switch self {
    case .default: "hand.raised"
    case .auto: "sparkles"
    case .acceptEdits: "pencil.and.list.clipboard"
    case .plan: "map"
    case .bypassPermissions: "exclamationmark.shield"
    }
  }
}

extension EffortLevel {
  var title: LocalizedStringKey {
    switch self {
    case .low: "Low"
    case .medium: "Medium"
    case .high: "High"
    case .xhigh: "Extra high"
    case .max: "Max"
    }
  }
}

// Speech to text into the composer, with the system recognizer.
@MainActor
@Observable
final class Dictation {
  private(set) var on = false
  // The composer's text with what was heard so far.
  private(set) var text: String?
  var error: String?

  private var base = ""
  private var engine: AVAudioEngine?
  private var request: SFSpeechAudioBufferRecognitionRequest?
  private var task: SFSpeechRecognitionTask?

  func start(after current: String) {
    guard !on else { return }
    on = true
    error = nil
    text = nil
    base = current
    Task {
      guard await Self.authorize() else {
        error = String(localized: "Dictation needs microphone and speech recognition access in Settings.")
        on = false
        return
      }
      guard on else { return }
      do {
        try begin()
      } catch {
        self.error = error.localizedDescription
        stop()
      }
    }
  }

  func stop() {
    guard on || engine != nil else { return }
    on = false
    engine?.stop()
    engine?.inputNode.removeTap(onBus: 0)
    request?.endAudio()
    task?.finish()
    engine = nil
    request = nil
    task = nil
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  private func begin() throws {
    guard let recognizer = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(), recognizer.isAvailable else {
      throw DictationError.unavailable
    }
    let session = AVAudioSession.sharedInstance()
    try session.setCategory(.record, mode: .measurement, options: .duckOthers)
    try session.setActive(true, options: .notifyOthersOnDeactivation)

    let request = SFSpeechAudioBufferRecognitionRequest()
    request.shouldReportPartialResults = true
    request.addsPunctuation = true
    let engine = AVAudioEngine()
    let input = engine.inputNode
    input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0), block: Self.feed(RequestBox(request: request)))
    engine.prepare()
    try engine.start()

    task = recognizer.recognitionTask(with: request, resultHandler: Self.results { heard, final, failed in
      Task { @MainActor in self.heard(heard, final: final, failed: failed) }
    })
    self.engine = engine
    self.request = request
  }

  private func heard(_ heard: String?, final: Bool, failed: Bool) {
    guard on else { return }
    if let heard { text = base + heard }
    if final || failed { stop() }
  }

  enum DictationError: LocalizedError {
    case unavailable
    var errorDescription: String? { String(localized: "Dictation isn't available right now.") }
  }

  // The recognizer and the audio tap call back off the main thread, so their
  // closures are made outside the main actor.
  nonisolated private static func feed(_ box: RequestBox) -> @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void {
    { buffer, _ in box.request.append(buffer) }
  }

  nonisolated private static func results(_ deliver: @escaping @Sendable (String?, Bool, Bool) -> Void) -> @Sendable (SFSpeechRecognitionResult?, (any Error)?) -> Void {
    { result, error in
      deliver(result?.bestTranscription.formattedString, result?.isFinal ?? false, error != nil)
    }
  }

  nonisolated private static func authorize() async -> Bool {
    let speech = await withCheckedContinuation { (c: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
      SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
    }
    guard speech == .authorized else { return false }
    return await AVAudioApplication.requestRecordPermission()
  }
}

// Once recording starts, the request is only appended to from the audio thread.
private final class RequestBox: @unchecked Sendable {
  let request: SFSpeechAudioBufferRecognitionRequest
  init(request: SFSpeechAudioBufferRecognitionRequest) { self.request = request }
}
