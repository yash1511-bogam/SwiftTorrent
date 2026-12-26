import CloudStorage
import SwiftUI

/// What a cloud service needs to connect, or the details of a saved connection, inside its row.
/// A connection is only kept after a file could really be saved there.
struct ConnectionForm: View {
  @Environment(TorrentStore.self) private var store
  @Environment(CloudStore.self) private var cloud
  private let existing: CloudAccount?
  @State private var account: CloudAccount
  @State private var connecting: Task<Void, Never>?
  @State private var problem: String?
  /// It works, but there's something to know about it.
  @State private var cannotDelete = false
  /// Called when it's connected, or saved.
  private let onFinish: (CloudAccount) -> Void

  init(provider: CloudProvider, onFinish: @escaping (CloudAccount) -> Void) {
    existing = nil
    _account = State(initialValue: CloudAccount(provider: provider, name: "", values: [.security: FTPSecurity.explicitTLS.rawValue]))
    self.onFinish = onFinish
  }

  /// Saved credentials aren't shown again. Their fields start empty, and only replace what's saved when they're filled in.
  init(changing account: CloudAccount, onFinish: @escaping (CloudAccount) -> Void) {
    existing = account
    var shown = account
    for field in account.provider.fields where field.isCredential { shown[field] = "" }
    _account = State(initialValue: shown)
    self.onFinish = onFinish
  }

  private var provider: CloudProvider { account.provider }

  /// What would be saved: the fields, with credentials that were left empty taken from the saved connection.
  private var complete: CloudAccount {
    var result = account
    if let existing { for field in provider.fields where field.isCredential && account[field].isEmpty { result[field] = existing[field] } }
    if result.name.trimmingCharacters(in: .whitespaces).isEmpty { result.name = provider.title }
    // Another server has another key.
    if existing?[.host] != result[.host] || existing?[.port] != result[.port] { result.hostKey = nil }
    return result
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      if existing == nil {
        VStack(alignment: .leading, spacing: 4) {
          Text(provider.guide).foregroundStyle(.secondary)
          if let url = provider.guideURL { Link("Show Instructions", destination: url) }
        }
        .font(.callout)
      }
      Form {
        TextField("Name", text: $account.name, prompt: Text(provider.title))
        ForEach(provider.fields) { row($0) }
      }
      .formStyle(.columns)
      .textFieldStyle(.roundedBorder)
      .disabled(connecting != nil || cannotDelete)
      .onSubmit(connect)
      note.font(.callout)
      buttons
    }
    .frame(maxWidth: 560, alignment: .leading)
    .fixedSize(horizontal: false, vertical: true)
    .onDisappear { connecting?.cancel() }
  }

  @ViewBuilder private var note: some View {
    if let problem {
      ProblemLabel(text: problem)
    } else if cannotDelete {
      ProblemLabel(
        text: String(localized: "Connected. These credentials can’t delete files, so SwiftTorrent can’t either. A small test file is still in your storage."),
        isWarning: true)
    } else if provider == .ftp, account[.security] == FTPSecurity.none.rawValue {
      ProblemLabel(
        text: String(localized: "Without encryption, others on the network can read your password and files. Only use this on a network you trust."),
        isWarning: true)
    } else if existing != nil {
      Label("Saved credentials stay hidden. To replace one, enter a new one.", systemImage: "lock.shield").foregroundStyle(.secondary)
    }
  }

  private var buttons: some View {
    HStack(spacing: 10) {
      if connecting != nil {
        ProgressView().controlSize(.small)
        Text("Checking…").foregroundStyle(.secondary)
      }
      Spacer()
      if cannotDelete {
        Button("Done") { onFinish(account) }
      } else {
        if let connecting { Button("Cancel") { connecting.cancel() } }
        Button(existing == nil ? "Connect" : "Save", action: connect)
          .buttonStyle(.borderedProminent)
          .disabled(connecting != nil || complete.missingField != nil)
      }
    }
  }

  @ViewBuilder private func row(_ field: CloudField) -> some View {
    let value = Binding(get: { account[field] }, set: { account[field] = $0; problem = nil })
    let title = provider.title(of: field)
    let isKept = field.isCredential && !(existing?[field].isEmpty ?? true)
    // The same dots for every length, so they give nothing away.
    let prompt = isKept ? "••••••••••••" : provider.isOptional(field) && field != .port ? String(localized: "Optional") : provider.example(of: field)
    switch field {
    case .security:
      Picker(title, selection: value) { ForEach(FTPSecurity.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) } }
    case .privateKey:
      LabeledContent(title) {
        HStack {
          Text(account[field].isEmpty ? prompt : String(localized: "Added")).foregroundStyle(.secondary)
          Button("Choose File…") { choosePrivateKey(value) }
          Button("Paste") { value.wrappedValue = NSPasteboard.general.string(forType: .string) ?? "" }
        }
      }
    case _ where field.isSecret: SecureField(title, text: value, prompt: Text(prompt))
    default: TextField(title, text: value, prompt: Text(prompt)).autocorrectionDisabled()
    }
  }

  private func choosePrivateKey(_ value: Binding<String>) {
    let panel = NSOpenPanel()
    panel.showsHiddenFiles = true
    panel.message = String(localized: "Choose your private key. It’s often in the hidden folder .ssh.")
    guard panel.runModal() == .OK, let url = panel.url else { return }
    if let text = try? String(contentsOf: url, encoding: .utf8), text.contains("PRIVATE KEY") {
      value.wrappedValue = text
    } else {
      problem = CloudError.invalidPrivateKey.localizedDescription
    }
  }

  private func connect() {
    guard connecting == nil, !cannotDelete, complete.missingField == nil else { return }
    let account = complete
    problem = nil
    connecting = Task {
      defer { connecting = nil }
      do {
        let canDelete = try await cloud.connect(account)
        if existing != nil { store.connectionChanged(account.id) }
        if canDelete { return onFinish(account) }
        // It's saved, so what was entered isn't needed here anymore.
        for field in provider.fields where field.isCredential { self.account[field] = "" }
        cannotDelete = true
      } catch is CancellationError {
      } catch {
        problem = error.localizedDescription
      }
    }
  }
}
