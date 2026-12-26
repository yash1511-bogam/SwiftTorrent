import CloudStorage
import SwiftUI

/// Names, symbols and wording for each cloud service.
extension CloudProvider {
  /// The service's own name, which isn't translated.
  var title: String {
    switch self {
    case .backblaze: "Backblaze B2"
    case .r2: "Cloudflare R2"
    case .s3: "Amazon S3"
    case .azure: "Azure Blob Storage"
    case .gcs: "Google Cloud Storage"
    case .sftp: "SFTP"
    case .ftp: "FTP"
    case .box: "Box"
    case .oneDrive: "OneDrive for Business"
    }
  }

  /// The company's own logo. SFTP and FTP belong to no company, so they show a server.
  var logo: Image {
    switch self {
    case .sftp, .ftp: Image(systemName: "server.rack")
    default: Image("Cloud-\(rawValue)")
    }
  }

  /// Where to get what it needs.
  var guide: String {
    switch self {
    case .backblaze:
      String(localized: "In Backblaze, open Application Keys and add a key that can read and write your bucket. The master key doesn’t work here.")
    case .r2: String(localized: "In the Cloudflare dashboard, open R2 › API Tokens and create a token with Object Read & Write permission.")
    case .s3:
      String(localized: "In the AWS console, create an IAM user that can list, read, write and delete objects in your bucket, then create an access key for it.")
    case .azure: String(localized: "In the Azure portal, open your storage account › Access keys and copy one of the keys.")
    case .gcs:
      String(localized: "In the Google Cloud console, open Cloud Storage › Settings › Interoperability and create an HMAC key for a service account.")
    case .sftp: String(localized: "Use your server’s user name with a password or a private key. If the key has a passphrase, enter it as the password.")
    case .ftp: String(localized: "Use the user name and password from your server or hosting provider.")
    case .box:
      String(localized: "In the Box Developer Console, create a custom app with Client Credentials Grant, choose Write all files, and have an admin authorize it.")
    case .oneDrive:
      String(localized: "In Microsoft Entra, register an app, give it the application permission Files.ReadWrite.All with admin consent, and add a client secret. Personal OneDrive accounts can only be used by signing in, so they aren’t supported.")
    }
  }

  var guideURL: URL? {
    let text: String? =
      switch self {
      case .backblaze: "https://www.backblaze.com/docs/cloud-storage-create-and-manage-app-keys"
      case .r2: "https://developers.cloudflare.com/r2/api/tokens/"
      case .s3: "https://docs.aws.amazon.com/IAM/latest/UserGuide/id_credentials_access-keys.html"
      case .azure: "https://learn.microsoft.com/azure/storage/common/storage-account-keys-manage"
      case .gcs: "https://cloud.google.com/storage/docs/authentication/hmackeys"
      case .box: "https://developer.box.com/guides/authentication/client-credentials/"
      case .oneDrive: "https://learn.microsoft.com/graph/auth-v2-service"
      case .sftp, .ftp: nil
      }
    return text.flatMap(URL.init(string:))
  }

  func title(of field: CloudField) -> String {
    switch field {
    case .keyID:
      self == .backblaze ? String(localized: "Key ID") : self == .gcs ? String(localized: "Access Key") : String(localized: "Access Key ID")
    case .secretKey:
      switch self {
      case .backblaze: String(localized: "Application Key")
      case .azure: String(localized: "Access Key")
      case .gcs: String(localized: "Secret")
      default: String(localized: "Secret Access Key")
      }
    case .accountID: String(localized: "Account ID")
    case .accountName: String(localized: "Storage Account")
    case .region: String(localized: "Region")
    case .bucket: self == .azure ? String(localized: "Container") : String(localized: "Bucket")
    case .host: String(localized: "Server")
    case .port: String(localized: "Port")
    case .security: String(localized: "Security")
    case .username: String(localized: "User Name")
    case .password: String(localized: "Password")
    case .privateKey: String(localized: "Private Key")
    case .clientID: String(localized: "Client ID")
    case .clientSecret: String(localized: "Client Secret")
    case .enterpriseID: String(localized: "Enterprise ID")
    case .tenantID: String(localized: "Tenant ID")
    case .userEmail: String(localized: "User’s Email")
    }
  }

  /// An example in the empty field. These aren't translated.
  func example(of field: CloudField) -> String {
    switch field {
    case .region: "us-east-1"
    case .bucket: "my-files"
    case .host: "\(rawValue).example.com"
    case .port: self == .sftp ? "22" : "21"
    case .userEmail: "name@example.com"
    default: ""
    }
  }
}

extension FTPSecurity {
  var title: String {
    switch self {
    case .explicitTLS: String(localized: "TLS (recommended)")
    case .implicitTLS: String(localized: "TLS from the start")
    case .none: String(localized: "None")
    }
  }
}

/// A service's logo on a white tile, as the companies ask for, which also suits dark windows.
struct CloudIcon: View {
  let provider: CloudProvider
  var size: CGFloat = 32

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: size * 0.24)
    Group {
      switch provider {
      case .sftp, .ftp:
        provider.logo.font(.system(size: size * 0.44, weight: .medium)).foregroundStyle(Color(white: 0.35))
      default:
        // Amazon's logo is a tile of its own.
        provider.logo.resizable().scaledToFit().padding(provider == .s3 ? 0 : size * 0.15)
      }
    }
    .frame(width: size, height: size)
    .background(.white)
    .clipShape(shape)
    .overlay { shape.strokeBorder(.black.opacity(0.12), lineWidth: 0.5) }
    .accessibilityHidden(true)
  }
}

/// A problem, shown where it happened.
struct ProblemLabel: View {
  let text: String
  var isWarning = false

  var body: some View {
    Label {
      Text(text).fixedSize(horizontal: false, vertical: true)
    } icon: {
      Image(systemName: isWarning ? "exclamationmark.triangle.fill" : "xmark.octagon.fill")
    }
    .foregroundStyle(isWarning ? .orange : .red)
    .textSelection(.enabled)
  }
}
