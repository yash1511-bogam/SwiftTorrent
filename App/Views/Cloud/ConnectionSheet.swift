import CloudStorage
import SwiftUI

/// Adds a cloud service, or changes the keys of one. It's only kept after a file could really be saved there.
struct ConnectionSheet: View {
  @Environment(TorrentStore.self) private var store
  @Environment(CloudStore.self) private var cloud
  @Environment(\.dismiss) private var dismiss
  let existing: CloudAccount?
  @State private var account: CloudAccount
  @State private var connecting: Task<Void, Never>?
  @State private var problem: String?
  /// It works, but there's something to know about it.
  @State private var cannotDelete = false
  var onConnect: (CloudAccount) -> Void

  init(provider: CloudProvider, onConnect: @escaping (CloudAccount) -> Void = { _ in }) {
    existing = nil
    _account = State(initialValue: CloudAccount(provider: provider, name: "", values: [.security: FTPSecurity.explicitTLS.rawValue]))
    self.onConnect = onConnect
  }

  /// Secrets aren't shown again, so they start empty and only replace the saved ones when they're filled in.
  init(changing account: CloudAccount) {
    existing = account
    var shown = account
    for field in account.provider.fields where field.isSecret { shown[field] = "" }
    _account = State(initialValue: shown)
    onConnect = { _ in }
  }

  private var provider: CloudProvider { account.provider }

  /// What would be saved: the fields, with secrets that were left empty taken from the saved connection.
  private var complete: CloudAccount {
    var result = account
    if let existing { for field in provider.fields where field.isSecret && account[field].isEmpty { result[field] = existing[field] } }
    if result.name.trimmingCharacters(in: .whitespaces).isEmpty { result.name = provider.title }
    // Another server has another key.
    if existing?[.host] != result[.host] || existing?[.port] != result[.port] { result.hostKey = nil }
    return result
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          HStack(spacing: 12) {
            CloudIcon(provider: provider, size: 40)
            VStack(alignment: .leading, spacing: 3) {
              Text(provider.title).font(.headline)
              Text(provider.guide)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
              if let url = provider.guideURL { Link("Show Instructions", destination: url).font(.callout) }
            }
          }
          .padding(.vertical, 4)
        }
        Section {
          TextField("Name", text: $account.name, prompt: Text(provider.title))
          ForEach(provider.fields) { row($0) }
        } footer: {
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
          } else {
            Label("Your keys are saved on this Mac only, protected by post-quantum encryption and its Secure Enclave.", systemImage: "lock.shield")
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
      }
      .formStyle(.grouped)
      .disabled(connecting != nil || cannotDelete)
      .navigationTitle(existing == nil ? "Add Cloud Storage" : "Edit Connection")
      .toolbar {
        if cannotDelete {
          ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
        } else {
          ToolbarItem(placement: .cancellationAction) {
            Button("Cancel") {
              connecting?.cancel()
              dismiss()
            }
          }
          ToolbarItem(placement: .confirmationAction) {
            Button(action: connect) {
              if connecting != nil {
                HStack(spacing: 6) {
                  ProgressView().controlSize(.small)
                  Text("Checking…")
                }
              } else {
                Text(existing == nil ? "Connect" : "Save")
              }
            }
            .disabled(connecting != nil || complete.missingField != nil)
          }
        }
      }
    }
    .frame(width: 520, height: provider == .sftp || provider == .oneDrive ? 500 : 470)
    .onDisappear { connecting?.cancel() }
  }

  @ViewBuilder private func row(_ field: CloudField) -> some View {
    let value = Binding(get: { account[field] }, set: { account[field] = $0; problem = nil })
    let title = provider.title(of: field)
    let isKept = existing != nil && field.isSecret && !(existing?[field].isEmpty ?? true)
    let prompt = isKept ? String(localized: "Unchanged") : provider.isOptional(field) && field != .port ? String(localized: "Optional") : provider.example(of: field)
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
    let account = complete
    problem = nil
    connecting = Task {
      defer { connecting = nil }
      do {
        let canDelete = try await cloud.connect(account)
        if existing != nil { store.connectionChanged(account.id) }
        onConnect(account)
        if canDelete { dismiss() } else { cannotDelete = true }
      } catch is CancellationError {
      } catch {
        problem = error.localizedDescription
      }
    }
  }
}
