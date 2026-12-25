import Foundation
import Synchronization

/// Requests to cloud services, tried again when the network or the service has a bad moment.
struct HTTPClient: Sendable {
  typealias Response = (data: Data, http: HTTPURLResponse)

  /// Only tests replace it, with services that are simulated.
  nonisolated(unsafe) static var session = makeSession()

  static func makeSession(simulating services: [AnyClass] = []) -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 60
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.urlCache = nil
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.httpMaximumConnectionsPerHost = 8
    configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
    if !services.isEmpty { configuration.protocolClasses = services }
    return URLSession(configuration: configuration)
  }

  /// - Parameters:
  ///   - attempts: How often to try. Uploading a part of a large file is worth more patience.
  ///   - problem: What a response means if it isn't a success. Nil lets it through.
  ///   - request: Makes the request. It's asked again each time, because signatures and tokens expire.
  static func send(
    attempts: Int = 3, body: Data? = nil, progress: (@Sendable (Int64) -> Void)? = nil,
    problem: @Sendable (Response) async -> CloudError?, request: @Sendable () async throws -> URLRequest
  ) async throws -> Response {
    var attempt = 1
    while true {
      try Task.checkCancellation()
      let failure: any Error
      var delay = Double(1 << min(attempt - 1, 4))
      do {
        var request = try await request()
        // Set by hand because URLSession would otherwise claim it's a web form, which breaks signatures.
        if body != nil, request.value(forHTTPHeaderField: "Content-Type") == nil {
          request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        }
        let delegate = TaskDelegate(progress: progress)
        let (data, response) =
          if let body { try await session.upload(for: request, from: body, delegate: delegate) } else {
            try await session.data(for: request, delegate: delegate)
          }
        guard let http = response as? HTTPURLResponse else { throw CloudError.busy }
        let result = Response(data, http)
        if [408, 429, 500, 502, 503, 504].contains(http.statusCode) {
          failure = CloudError.busy
          if let wait = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) { delay = min(max(wait, delay), 60) }
        } else if let problem = await problem(result) {
          throw problem
        } else {
          return result
        }
      } catch {
        let known = CloudError.from(error)
        guard let known = known as? CloudError, known.isTemporary else { throw known }
        failure = known
      }
      progress?(0)
      guard attempt < attempts else { throw failure }
      attempt += 1
      try await Task.sleep(for: .seconds(delay * Double.random(in: 0.8...1.2)))
    }
  }

  /// Reports what's been sent. Redirects are left to the caller: following one by itself would hand the
  /// keys in the request to another server.
  private final class TaskDelegate: NSObject, URLSessionTaskDelegate {
    let progress: (@Sendable (Int64) -> Void)?
    init(progress: (@Sendable (Int64) -> Void)?) { self.progress = progress }

    func urlSession(
      _ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64
    ) {
      progress?(totalBytesSent)
    }

    func urlSession(
      _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
      completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
      completionHandler(nil)
    }
  }
}

extension HTTPURLResponse {
  var isSuccess: Bool { (200..<300).contains(statusCode) }
}

/// What's been sent of each part, added up.
final class PartProgress: Sendable {
  private let before: Int64
  private let sent = Mutex<[Int: Int64]>([:])

  init(before: Int64) { self.before = before }

  func update(_ index: Int, _ bytes: Int64) -> Int64 {
    sent.withLock {
      $0[index] = bytes
      return $0.values.reduce(before, +)
    }
  }
}

/// Runs work on many things, a few at a time.
func forEachConcurrently<Element: Sendable>(
  _ elements: [Element], atOnce: Int = 8, _ work: @escaping @Sendable (Element) async throws -> Void
) async throws {
  try await withThrowingTaskGroup(of: Void.self) { group in
    var iterator = elements.makeIterator()
    for _ in 0..<atOnce { if let element = iterator.next() { group.addTask { try await work(element) } } }
    while try await group.next() != nil {
      if let element = iterator.next() { group.addTask { try await work(element) } }
    }
  }
}

/// Just enough XML for what S3 and Azure answer.
final class XMLElement {
  let name: String
  fileprivate(set) var text = ""
  fileprivate(set) var children: [XMLElement] = []
  init(name: String) { self.name = name }

  subscript(name: String) -> XMLElement? { children.first { $0.name == name } }
  func all(_ name: String) -> [XMLElement] { children.filter { $0.name == name } }
  /// The text of an element inside this one, such as "Properties/Content-Length".
  func text(_ path: String) -> String? {
    path.split(separator: "/").reduce(self as XMLElement?) { $0?[String($1)] }?.text.trimmingCharacters(in: .newlines)
  }

  static func parse(_ data: Data) -> XMLElement? {
    let delegate = Delegate()
    let parser = XMLParser(data: data)
    parser.shouldProcessNamespaces = true
    parser.delegate = delegate
    return parser.parse() ? delegate.root.children.first : nil
  }

  private final class Delegate: NSObject, XMLParserDelegate {
    let root = XMLElement(name: "")
    private lazy var stack = [root]

    func parser(
      _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]
    ) {
      let element = XMLElement(name: name)
      stack.last?.children.append(element)
      stack.append(element)
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.text += string }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) { stack.removeLast() }
  }
}
