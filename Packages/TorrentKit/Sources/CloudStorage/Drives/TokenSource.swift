import Foundation

/// Gets short-lived access tokens with an app's own credentials, without anyone signing in.
actor TokenSource {
  private let request: @Sendable () throws -> URLRequest
  private let form: [String: String]
  private var token: (value: String, expires: Date)?
  private var pending: Task<String, any Error>?

  init(form: [String: String], request: @escaping @Sendable () throws -> URLRequest) {
    self.form = form
    self.request = request
  }

  func value() async throws -> String {
    if let token, token.expires > .now { return token.value }
    if let pending { return try await pending.value }
    let task = Task { try await fetch() }
    pending = task
    defer { pending = nil }
    return try await task.value
  }

  /// Forgets a token the service no longer accepts.
  func forget() { token = nil }

  private func fetch() async throws -> String {
    let body = form.map { "\($0.key)=\(CloudPath.escape($0.value, keepingSlashes: false))" }.joined(separator: "&")
    let request = self.request
    let answer = try await HTTPClient.send(body: Data(body.utf8)) { response in
      // Services answer 400 or 401 for anything wrong with the credentials.
      response.http.isSuccess ? nil : response.http.statusCode < 500 ? .invalidCredentials : .busy
    } request: {
      var request = try request()
      request.httpMethod = "POST"
      request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
      return request
    }
    struct Token: Decodable {
      var access_token: String
      var expires_in: Double
    }
    guard let decoded = try? JSONDecoder().decode(Token.self, from: answer.data) else { throw CloudError.busy }
    token = (decoded.access_token, .now + max(decoded.expires_in - 120, 30))
    return decoded.access_token
  }
}

extension Data {
  init(json: [String: Any]) { self = (try? JSONSerialization.data(withJSONObject: json, options: [.withoutEscapingSlashes])) ?? Data() }
  var json: [String: Any]? { try? JSONSerialization.jsonObject(with: self) as? [String: Any] }
}
