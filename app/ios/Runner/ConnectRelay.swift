import Foundation

// All callbacks are asynchronous on the owning engine's serial queue.
protocol RelayTransport: AnyObject {
  func post(_ request: URLRequest, completion: @escaping (HTTPURLResponse?, Data) -> Void)
  func upgrade(_ request: URLRequest, opened: @escaping () -> Void, ended: @escaping (Bool) -> Void)
  func receive(_ completion: @escaping (Data?) -> Void)
  func send(_ bytes: Data, completion: @escaping (Bool) -> Void)
  func cancel()
}

final class ConnectRelay {
  enum Reply { case opened, bytes(Data), done, failed }
  typealias Completion = (Reply) -> Void
  private enum Phase { case idle, refreshing, upgrading, active, eof, closed }
  private var phase = Phase.idle
  private let registration: ConnectVault.Session
  private let transport: RelayTransport
  private let now: () -> Int64
  private var opening, reading, writing: Completion?
  private var deadline: Int64 = 0
  var closed: Bool { phase == .closed }

  init(_ registration: ConnectVault.Session, transport: RelayTransport,
       now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970) }) {
    self.registration = registration; self.transport = transport; self.now = now
  }
  deinit { transport.cancel() }

  private struct Credential: Decodable {
    let credentialId, bearer: String
    let expiresAt: Int64
  }
  private func request(_ url: URL, bearer: String) -> URLRequest {
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
    request.httpShouldHandleCookies = false
    request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
    return request
  }
  func open(_ completion: @escaping Completion) {
    guard phase == .idle else { completion(.failed); return }
    phase = .refreshing; opening = completion
    authorize { origin, grant in
      let path = "/v1/refresh/\(self.registration.scope.server)/\(grant.deviceID)/relay"
      guard let url = URL(string: origin + path) else { self.close(); return }
      var post = self.request(url, bearer: String(decoding: grant.refresh, as: UTF8.self))
      post.httpMethod = "POST"; post.httpBody = Data()
      self.transport.post(post) { [weak self] response, data in
        self?.refreshed(url, response, data)
      }
    }
  }
  private func refreshed(_ url: URL, _ response: HTTPURLResponse?, _ data: Data) {
    guard phase == .refreshing else { return }
    let time = now()
    guard response?.statusCode == 201, response?.url?.absoluteString == url.absoluteString,
          response?.value(forHTTPHeaderField: "Location") == nil, data.count <= 4096,
          let credential = try? JSONDecoder().decode(Credential.self, from: data),
          (try? ConnectScope.identifier(credential.credentialId)) != nil,
          credential.bearer.utf8.count == 64,
          credential.bearer.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
          credential.expiresAt > time, credential.expiresAt <= time + 120,
          let text = String(data: data, encoding: .utf8),
          text.range(of: #"\"expiresAt\"\s*:\s*[0-9]+\s*[,}]"#, options: .regularExpression) != nil
    else { close(); return }
    phase = .upgrading; deadline = credential.expiresAt
    authorize { origin, grant in
      let path = "/v1/relay/\(self.registration.scope.server)/\(grant.deviceID)/device"
      guard let endpoint = URL(string: "wss://" + origin.dropFirst(8) + path) else { self.close(); return }
      self.transport.upgrade(self.request(endpoint, bearer: credential.bearer), opened: { [weak self] in
        self?.opened()
      }, ended: { [weak self] clean in self?.ended(clean) })
    }
  }
  private func authorize(_ action: (String, ConnectGrant) -> Void) {
    do { try registration.withRelay(action) } catch { close() }
  }
  private func opened() {
    guard phase == .upgrading, now() < deadline else { close(); return }
    authorize { _, _ in
      phase = .active
      let reply = opening; opening = nil; reply?(.opened)
    }
  }
  func read(_ completion: @escaping Completion) {
    if phase == .eof { completion(.done); return }
    guard phase == .active, reading == nil else { completion(.failed); return }
    reading = completion
    authorize { _, _ in
      transport.receive { [weak self] bytes in
        guard let self = self, self.phase == .active else { return }
        guard let bytes = bytes, (1...65536).contains(bytes.count) else { self.close(); return }
        self.authorize { _, _ in
          let reply = self.reading; self.reading = nil; reply?(.bytes(bytes))
        }
      }
    }
  }
  func write(_ bytes: Data, _ completion: @escaping Completion) {
    guard phase == .active, writing == nil, (1...65536).contains(bytes.count) else { completion(.failed); return }
    writing = completion
    authorize { _, _ in
      transport.send(bytes) { [weak self] ok in
        guard let self = self, self.phase == .active else { return }
        guard ok else { self.close(); return }
        self.authorize { _, _ in
          let reply = self.writing; self.writing = nil; reply?(.done)
        }
      }
    }
  }
  private func ended(_ clean: Bool) {
    guard phase == .active, clean else { close(); return }
    phase = .eof
    let reader = reading, writer = writing; reading = nil; writing = nil
    transport.cancel(); reader?(.done); writer?(.failed)
  }
  func close() {
    guard phase != .closed else { return }
    phase = .closed
    let pending = [opening, reading, writing]; opening = nil; reading = nil; writing = nil
    transport.cancel(); pending.forEach { $0?(.failed) }
  }
}

#if os(iOS)
// Independent ephemeral sessions for the two credentials. Delegates and channel
// state run on the same serial queue; neither session shares cookies or a cache.
final class NativeRelayTransport: NSObject, RelayTransport, URLSessionWebSocketDelegate, URLSessionDataDelegate, @unchecked Sendable {
  private let callbacks = OperationQueue()
  private var http, ws: URLSession?
  private var refresh: URLSessionDataTask?
  private var socket: URLSessionWebSocketTask?
  private var response = Data()
  private var posted: ((HTTPURLResponse?, Data) -> Void)?
  private var opened: (() -> Void)?
  private var ended: ((Bool) -> Void)?

  init(queue: DispatchQueue) {
    super.init()
    callbacks.maxConcurrentOperationCount = 1
    callbacks.underlyingQueue = queue
  }
  private func isolated() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.urlCache = nil; config.httpCookieStorage = nil; config.urlCredentialStorage = nil
    config.httpShouldSetCookies = false
    return URLSession(configuration: config, delegate: self, delegateQueue: callbacks)
  }
  func post(_ request: URLRequest, completion: @escaping (HTTPURLResponse?, Data) -> Void) {
    posted = completion; http = isolated()
    refresh = http?.dataTask(with: request); refresh?.resume()
  }
  func upgrade(_ request: URLRequest, opened: @escaping () -> Void, ended: @escaping (Bool) -> Void) {
    self.opened = opened; self.ended = ended
    ws = isolated(); socket = ws?.webSocketTask(with: request)
    socket?.maximumMessageSize = 65536; socket?.resume()
  }
  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
    completionHandler(nil)
    task.cancel()
    if task === socket { ended?(false) }
  }
  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    guard dataTask === refresh else { return }
    guard data.count <= 4096 - response.count else { dataTask.cancel(); posted?(nil, Data()); return }
    response.append(data)
  }
  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    if task === refresh {
      let callback = posted, body = response
      posted = nil; refresh = nil; response = Data()
      http?.finishTasksAndInvalidate(); http = nil
      callback?(error == nil ? task.response as? HTTPURLResponse : nil, body)
    } else if task === socket { ended?(socket?.closeCode == .normalClosure) }
  }
  func urlSession(_ session: URLSession, webSocketTask task: URLSessionWebSocketTask, didOpenWithProtocol selected: String?) {
    guard task === socket else { return }
    guard selected == nil, task.currentRequest?.url == task.originalRequest?.url else { ended?(false); return }
    opened?(); opened = nil
  }
  func urlSession(_ session: URLSession, webSocketTask task: URLSessionWebSocketTask,
                  didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
    if task === socket { ended?(closeCode == .normalClosure) }
  }
  func receive(_ completion: @escaping (Data?) -> Void) {
    socket?.receive { [weak self] result in
      if case .success(.data(let bytes)) = result { completion(bytes) }
      else if case .failure = result, self?.socket?.closeCode == .normalClosure { self?.ended?(true) }
      else { completion(nil) }
    }
  }
  func send(_ bytes: Data, completion: @escaping (Bool) -> Void) {
    socket?.send(.data(bytes)) { completion($0 == nil) }
  }
  func cancel() {
    opened = nil; ended = nil; posted = nil; response = Data()
    refresh = nil; socket?.cancel(with: .goingAway, reason: nil); socket = nil
    http?.invalidateAndCancel(); http = nil; ws?.invalidateAndCancel(); ws = nil
  }
}
#endif
