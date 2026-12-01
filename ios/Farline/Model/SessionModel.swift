// One open session: a snapshot, then the server's patches. Any gap (server
// restart, the app being suspended) is healed by fetching the snapshot again.
import Foundation
import Observation
import UIKit

// A message on its way, drawn at the end of the thread from the moment Send is
// tapped until the server's copy arrives.
struct Outgoing: Identifiable {
  let id = UUID()
  let text: String
  let uploads: [String]
  // Thumbnails of the photos, and the names of the other files.
  var images: [UIImage] = []
  var files: [String] = []
}

@MainActor
@Observable
final class SessionModel {
  let id: String
  let api: APIClient

  private(set) var state: SessionState?
  private(set) var items: [Item] = [] {
    didSet { itemsChanged() }
  }
  private(set) var blocks: [Block] = []
  // The tool call waiting for a yes or no, shown above the composer. Kept
  // rather than computed so the composer isn't redrawn by every patch.
  private(set) var pendingPermission: ToolItem?
  private(set) var outgoing: Outgoing?
  // Answered here and hidden at once; the server's patch follows.
  @ObservationIgnored private var decided: Set<String> = []
  @ObservationIgnored private var userIdsBeforeSend: Set<String> = []
  private(set) var hasEarlier = false
  private(set) var error: String?
  // Bumped when a turn finishes, for haptics.
  private(set) var finishedTurns = 0
  // When the current turn started, for the elapsed time.
  private(set) var runningSince: Date?
  // Text put back in the composer after a rewind.
  var draft: String?

  private var seq = 0
  private var all = false
  private var task: Task<Void, Never>?
  // False until the first snapshot: a turn that finished while the session
  // was closed shouldn't buzz as if it just ended.
  @ObservationIgnored private var synced = false

  // What each recent session looked like when it was last open. Opening it
  // again shows that at once, instead of a spinner, while a fresh snapshot loads.
  private struct Seen {
    let state: SessionState
    let items: [Item]
    let hasEarlier: Bool
  }
  private static var seen: [String: Seen] = [:]
  private static var seenOrder: [String] = []

  init(id: String, api: APIClient) {
    self.id = id
    self.api = api
    if let last = Self.seen[id] {
      setState(last.state, counting: false)
      items = last.items
      hasEarlier = last.hasEarlier
      itemsChanged()
    }
  }

  private func remember() {
    guard let state else { return }
    Self.seen[id] = Seen(state: state, items: items, hasEarlier: hasEarlier)
    Self.seenOrder.removeAll { $0 == id }
    Self.seenOrder.append(id)
    if Self.seenOrder.count > 12 { Self.seen[Self.seenOrder.removeFirst()] = nil }
  }

  var running: Bool { state?.status == .running }
  var busyElsewhere: Bool { state?.status == .busyElsewhere }
  // Working, or waiting on the user.
  var busy: Bool { state?.status == .running || state?.status == .requiresAction }

  private func itemsChanged() {
    blocks = Block.build(items)
    refreshPermission()
    // The server has the message we were showing: its copy takes over.
    if outgoing != nil, items.contains(where: { item in
      if case .user(let u) = item { return !userIdsBeforeSend.contains(u.id) }
      return false
    }) {
      outgoing = nil
    }
  }

  private func refreshPermission() {
    var next: ToolItem?
    for item in items {
      if case .tool(let t) = item, let ask = t.permission, ask.pending, !decided.contains(ask.reqId) {
        next = t
        break
      }
    }
    if next != pendingPermission { pendingPermission = next }
  }

  // A reply is arriving, so the thinking dots step aside.
  var streamingText: Bool {
    if case .text(let t)? = items.last { return t.streaming == true }
    return false
  }

  func steps(_ id: String) -> [Step]? {
    for block in blocks {
      if case .steps(let sid, let steps) = block, sid == id { return steps }
    }
    return nil
  }

  func connect() {
    task?.cancel()
    task = Task { [weak self] in await self?.run() }
  }

  func disconnect() {
    task?.cancel()
    task = nil
    remember()
  }

  func loadAll() {
    all = true
    connect()
  }

  private func run() async {
    outer: while !Task.isCancelled {
      do {
        let snap = try await api.snapshot(id, all: all)
        if Task.isCancelled { return }
        setState(snap.state, counting: synced)
        synced = true
        items = snap.items
        hasEarlier = snap.hasEarlier
        seq = snap.seq
        error = nil
        for try await event in api.events(id, since: snap.seq) {
          if Task.isCancelled { return }
          switch event.event {
          case "patch":
            guard let patch = try? JSONDecoder().decode(Patch.self, from: Data(event.data.utf8)) else { continue outer }
            // A missed patch: start over from a fresh snapshot.
            guard patch.seq == seq + 1 else { continue outer }
            seq = patch.seq
            if let s = patch.state { setState(s) }
            if patch.upserts != nil || patch.removes != nil { items.apply(patch) }
          case "reset":
            continue outer
          default:
            break
          }
        }
      } catch {
        if Task.isCancelled { return }
        // Only a failed snapshot is worth showing; a dropped stream just reconnects.
        if state == nil { self.error = error.localizedDescription }
      }
      try? await Task.sleep(for: .seconds(1.5))
    }
  }

  private func setState(_ s: SessionState, counting: Bool = true) {
    let was = state?.status
    state = s
    if s.status == .running, was != .running { runningSince = Date() }
    if counting, was == .running, s.status == .idle { finishedTurns += 1 }
    if s.status != .running { runningSince = nil }
  }

  // MARK: - Actions

  func send(_ message: Outgoing) async throws {
    userIdsBeforeSend = Set(items.compactMap { item -> String? in
      if case .user(let u) = item { return u.id }
      return nil
    })
    outgoing = message
    do {
      try await api.sendMessage(id, text: message.text, uploads: message.uploads)
    } catch {
      if outgoing?.id == message.id { outgoing = nil }
      throw error
    }
    // The stream nearly always brings the message before the reply lands. If
    // it's down, the next snapshot will: don't leave a copy standing.
    guard outgoing?.id == message.id else { return }
    let mine = message.id
    Task { [weak self] in
      try? await Task.sleep(for: .seconds(4))
      if self?.outgoing?.id == mine { self?.outgoing = nil }
    }
  }

  func interrupt() async {
    try? await api.interrupt(id)
  }

  // The card goes the moment it's tapped, and comes back if the server says no.
  func decide(_ reqId: String, _ decision: APIClient.Decision) async throws {
    decided.insert(reqId)
    refreshPermission()
    do {
      try await api.decide(id, reqId: reqId, decision: decision)
    } catch {
      decided.remove(reqId)
      refreshPermission()
      throw error
    }
  }

  func answer(_ reqId: String, _ answers: [String: String]?) async throws {
    try await api.answer(id, reqId: reqId, answers: answers)
  }

  func update(_ change: APIClient.SessionChange) async throws {
    let s = try await api.update(id, change)
    setState(s)
  }

  func editText(itemId: String, text: String) async throws {
    try await api.editText(id, itemId: itemId, text: text)
  }

  func react(itemId: String, emoji: String) async throws {
    try await api.react(id, itemId: itemId, emoji: emoji)
  }
}
