// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import CPortals
import Foundation

/// An ether that connects to a portal over HTTP as a visitor, as described by the "Over HTTP" section of the paradigm.
/// The portal is the host, and this side enters the names that it exposes. Each frame is sent as the body of one
/// `POST` request to the portal's address, packed in the ether's format, and each response carries at most one frame
/// back, packed in the same format. With `.json`, a frame is sent as JSON text (see `JsonPackager`) with
/// `Content-Type: application/json`, and a frame that has no JSON form is not sent. With `.cbor`, the bytes that the
/// core passes to `send` are the body, unchanged, with `Content-Type: application/cbor`, and the body of a response
/// is passed to `receive` unchanged, unless it is empty.
///
/// - Each connection, identified by the `from` and `to` of its frames, has at most one request in flight. A frame that
///   carries entries is sent immediately: it replaces the in-flight request, which is cancelled. No entry is lost,
///   because the newest frame carries every entry that is not acknowledged yet, and the portal resends the entries
///   that this side has not acknowledged. A frame that only acknowledges entries waits for the response to the
///   in-flight request, and is replaced by a newer frame if one is passed to `send` while it waits. A frame that is
///   identical to the in-flight one is ignored. The ended frame is sent immediately, and is resent only while its
///   request fails.
/// - A frame from the portal arrives only in a response, so the ether polls: if no frame is waiting, it sends a
///   connection's newest frame again `pollInterval` after the connection's last response, 1 second by default.
///   Polling stops when the connection's ended frame has been sent, or when a response carries the ended frame. The
///   request timeout is `requestTimeout`, 90 seconds by default, which allows a portal to hold a request open for up
///   to 60 seconds before it responds (long polling).
/// - Only the body of a `2xx` response is read, and at most 1,048,576 bytes of it. A longer body is discarded, and the
///   response is then handled like a response with an empty body.
/// - A request fails if the status of its response is not `2xx`, `401`, `403`, `404` or `415`, or if no response
///   arrives. The connection's newest frame is sent again after `retryDelay`, 1 second by default, and a frame that
///   is passed to `send` in the meantime waits until then. Redirects are never followed, so the token is sent only to
///   the portal's address: a request that gets a redirect response fails.
/// - `401`, `403`, `404` or `415` means that the portal rejects this client. A portal responds with `415` if it does
///   not read frames packed in the ether's format. The ether sends no further requests, and every connection on it ends
///   with `denied` and a message that includes the status.
///
/// The ether runs on the main actor. `who` is empty.
@MainActor public final class HttpEther: PortalsEther, RejectableEther {
  /// How a frame is packed in the body of a request or a response.
  public enum Format: Sendable {
    /// JSON text, converted with `JsonPackager`, with `Content-Type: application/json`.
    case json
    /// The bytes that the core packs, the paradigm's CBOR form, unchanged, with `Content-Type: application/cbor`.
    case cbor
  }

  private let url: URL
  private let format: Format
  private let token: (@MainActor () async -> String?)?
  private let session: URLSession
  private let pollInterval, retryDelay, requestTimeout: Duration
  private var receive: (@MainActor ([UInt8]) -> Void)?  // while attached
  private var ended: (@MainActor (String) -> Void)?  // while attached
  /// The connections that are polled, or whose ended frame is being sent, keyed by the `from` and `to` of their
  /// frames.
  private var connections: [String: Connection] = [:]
  /// The number of tasks that have not finished. Each task sends the requests of one connection and waits between
  /// them. After `detach`, none remains once the frames that were passed to `send` have been sent.
  private(set) var runningTasks = 0

  /// Creates an ether to a portal.
  ///
  /// - Parameters:
  ///   - url: The portal's address, such as `https://example.com/portal`. Every request is sent to it.
  ///   - format: How the frames in the bodies of the requests and responses are packed: `.json` for JSON text, or
  ///     `.cbor` for the core's bytes, unchanged. The portal must read the same format. The default is `.json`.
  ///   - token: Called before every request. The value that it returns is sent as `Authorization: Bearer <token>`.
  ///     If it returns nil, the request has no `Authorization` header. The default is nil: no request then has an
  ///     `Authorization` header.
  ///   - session: The session that sends the requests. The default is `URLSession.shared`.
  ///   - pollInterval: The delay between a connection's last response and its next poll, when no frame is waiting to
  ///     be sent. The default is 1 second.
  ///   - retryDelay: The delay before the connection's newest frame is sent again after a failed request. The default
  ///     is 1 second.
  ///   - requestTimeout: How long a request waits for its response before it fails. It must be longer than the time
  ///     that the portal holds a request open (long polling): the default of 90 seconds allows a hold of up to 60
  ///     seconds.
  public init(
    url: URL, format: Format = .json, token: (@MainActor () async -> String?)? = nil, session: URLSession = .shared,
    pollInterval: Duration = .seconds(1), retryDelay: Duration = .seconds(1), requestTimeout: Duration = .seconds(90)
  ) {
    self.url = url
    self.format = format
    self.token = token
    self.session = session
    self.pollInterval = pollInterval
    self.retryDelay = retryDelay
    self.requestTimeout = requestTimeout
  }

  public func attach(receive: @escaping @MainActor ([UInt8]) -> Void, ended: @escaping @MainActor (String) -> Void) {
    self.receive = receive
    self.ended = ended
  }

  public func send(_ frame: [UInt8]) {
    let body = format == .cbor ? Data(frame) : JsonPackager.pack(frame).map { Data($0.utf8) }
    guard receive != nil, let body, let head = frameHead(of: frame) else { return }
    let connection = connections[head.key] ?? Connection()
    // Nothing is sent after a connection's ended frame, and a frame that is identical to the in-flight one is ignored.
    guard !connection.isEnded, body != connection.inFlight else { return }
    connections[head.key] = connection
    connection.newest = body
    connection.isSent = false
    connection.isEnded = head.isEnded
    // The frame is sent immediately if the connection has no task, if its task is waiting to poll, if the frame is
    // the ended frame, or if it carries entries while a request is in flight: it then replaces that request.
    // Otherwise it waits for the response to the in-flight request, or for the end of the delay after a failed
    // request.
    let replacesRequest = head.hasEntries && connection.inFlight != nil
    if connection.task == nil || connection.phase == .pollDelay || head.isEnded || replacesRequest {
      connection.task?.cancel()
      connection.task = run(connection, head.key)
    }
  }

  /// Frames that were already passed to `send` are still sent: a frame that no request has carried, or whose request
  /// failed, is sent in one last request, and a request that carries an ended frame is allowed to finish. The
  /// responses to these requests are not read. Every other request is cancelled, and no timer remains.
  public func detach() {
    receive = nil
    ended = nil
    let detached = connections
    connections = [:]
    for (key, connection) in detached
    where !(connection.phase == .requesting && connection.isSent && connection.isEnded) {
      connection.task?.cancel()
      if connection.phase == .retryDelay || connection.phase == .requesting && !connection.isSent {
        connection.task = run(connection, key, last: true)
      }
    }
  }

  /// Starts a task that sends a connection's requests, the first one immediately. The task ends when it is cancelled,
  /// when the connection is no longer polled, or after its request if the ether no longer holds the connection.
  ///
  /// The task keeps a weak reference to the ether, so it ends when the ether is released. A task that `detach` starts
  /// (`last`) keeps a strong reference instead, until its one request has finished: the frame is sent even if the
  /// caller releases the ether right after `detach`.
  private func run(_ connection: Connection, _ key: String, last: Bool = false) -> Task<Void, Never> {
    connection.phase = .requesting
    connection.inFlight = nil
    runningTasks += 1
    return Task { [weak self, held = last ? self : nil] in
      var delay: Duration? = .zero
      while let wait = delay {
        if wait > .zero { try? await Task.sleep(for: wait) }
        guard let ether = held ?? self, !Task.isCancelled else { break }
        delay = await ether.request(connection, key)
      }
      self?.runningTasks -= 1
    }
  }

  /// Sends a connection's newest frame in one request, and handles the response.
  ///
  /// - Returns: The delay before the connection's next request, or nil if no request follows.
  private func request(_ connection: Connection, _ key: String) async -> Duration? {
    connection.phase = .requesting
    connection.isSent = true
    connection.inFlight = connection.newest
    let response = await post(connection.newest)
    guard !Task.isCancelled, connections[key] === connection else { return nil }
    connection.inFlight = nil
    switch response.status {
    case 200..<300:
      let frame: [UInt8]? =
        switch format {
        case .json: String(data: response.body, encoding: .utf8).flatMap(JsonPackager.unpack)
        // Empty bytes passed to `receive` would make the core resend what is not acknowledged on the ether.
        case .cbor: response.body.isEmpty ? nil : [UInt8](response.body)
        }
      // The connection has ended if its ended frame was sent, or if the response carries the ended frame.
      let hasEnded = connection.isEnded || frame.flatMap(frameHead(of:))?.isEnded == true
      if hasEnded { connections[key] = nil }
      if let frame { receive?(frame) }
      guard !hasEnded, !Task.isCancelled, connections[key] === connection else { return nil }
      guard connection.isSent else { return .zero }  // a frame was passed to `send` in the meantime
      connection.phase = .pollDelay
      return pollInterval
    case 401, 403, 404, 415:
      end("the portal rejects this client: HTTP \(response.status)")
      return nil
    default:
      connection.phase = .retryDelay
      return retryDelay
    }
  }

  /// Sends one frame, packed in the ether's format, as the body of a `POST` request.
  ///
  /// - Returns: The status and the body of the response. The status is 0 if no response arrived, and a body longer
  ///   than 1,048,576 bytes is returned empty (see `Exchange`).
  private func post(_ body: Data) async -> (status: Int, body: Data) {
    var request = URLRequest(url: url, timeoutInterval: requestTimeout / .seconds(1))
    request.httpMethod = "POST"
    request.setValue(format == .cbor ? "application/cbor" : "application/json", forHTTPHeaderField: "Content-Type")
    if let token = await token?() { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    request.httpBody = body
    guard !Task.isCancelled else { return (0, Data()) }
    return await Exchange().run(request, in: session)
  }

  /// Ends the ether because the portal rejects this client: every request is cancelled, no timer remains, and `ended`
  /// is called once.
  private func end(_ reason: String) {
    let ended = self.ended
    receive = nil
    self.ended = nil
    for connection in connections.values { connection.task?.cancel() }
    connections = [:]
    ended?(reason)
  }
}

/// The state of one connection: its newest frame, and the task that sends its requests, one at a time.
@MainActor private final class Connection {
  enum Phase {
    /// A request is in flight, or is about to be sent. A frame with entries that is passed to `send` replaces the
    /// in-flight request, and a frame that only acknowledges entries waits for its response.
    case requesting
    /// The delay before the next poll. A frame that is passed to `send` is sent immediately.
    case pollDelay
    /// The delay after a failed request. A frame that is passed to `send` waits until the delay ends.
    case retryDelay
  }

  /// The body of the connection's newest frame, packed in the ether's format. The next request carries it.
  var newest = Data()
  /// Whether a request has carried `newest`.
  var isSent = false
  /// The body of the in-flight request, or nil if no request is in flight.
  var inFlight: Data?
  /// Whether `newest` is the ended frame. The connection is then not polled.
  var isEnded = false
  var phase = Phase.requesting
  /// The task that sends the requests.
  var task: Task<Void, Never>?
}

/// Reads the head of a frame with the core's packager.
///
/// - Returns: The key of the frame's connection, which is its `from` and `to` separated by a space (an id cannot
///   contain a space), whether the frame is the ended frame, and whether it carries entries, or nil if the bytes are
///   not a frame.
private func frameHead(of frame: [UInt8]) -> (key: String, isEnded: Bool, hasEntries: Bool)? {
  frame.withUnsafeBufferPointer { frame in
    var reader = portal_reader_of(portal_bytes(at: frame.baseAddress, length: frame.count))
    var head = portal_piece()
    guard portal_cbor_unpack(&reader, &head, nil) else { return nil }
    let ids = [head.from, head.to].map {
      String(decoding: UnsafeBufferPointer(start: $0.at, count: $0.length), as: UTF8.self)
    }
    return (ids.joined(separator: " "), head.kind == UInt8(PORTAL_PIECE_ENDED.rawValue), head.count > 0)
  }
}

/// One request, run as a data task that has this object as its delegate. The body is read only if the status is
/// `2xx`, and at most 1,048,576 bytes of it: a longer body is discarded, and the task is cancelled, so that the rest of
/// the body is not downloaded. Every redirect is refused, so a redirect response is returned as the response to the
/// request.
private final class Exchange: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  private let lock = NSLock()
  // Guarded by `lock`: the status, which is 0 until a response arrives; the body; whether this object stopped reading
  // the body; and the continuation of the caller that waits for the result.
  private var status = 0, body = Data(), bodyDiscarded = false
  private var continuation: CheckedContinuation<(status: Int, body: Data), Never>?

  /// Runs the request.
  ///
  /// - Returns: The status and the body of the response. The status is 0 if no response arrived.
  func run(_ request: URLRequest, in session: URLSession) async -> (status: Int, body: Data) {
    let task = session.dataTask(with: request)
    task.delegate = self
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        lock.withLock { self.continuation = continuation }
        task.resume()
      }
    } onCancel: {
      task.cancel()
    }
  }

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse
  ) async -> URLSession.ResponseDisposition {
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0, readsBody = (200..<300).contains(status)
    lock.withLock { (self.status, bodyDiscarded) = (status, !readsBody) }
    return readsBody ? .allow : .cancel
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let discarded = lock.withLock {
      if !bodyDiscarded { body.append(data) }
      if body.count > 1_048_576 { (body, bodyDiscarded) = (Data(), true) }
      return bodyDiscarded
    }
    if discarded { dataTask.cancel() }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    let (continuation, result) = lock.withLock {
      defer { self.continuation = nil }
      return (self.continuation, error == nil || bodyDiscarded ? (status, body) : (0, Data()))
    }
    continuation?.resume(returning: result)
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest
  ) async -> URLRequest? {
    nil
  }
}
