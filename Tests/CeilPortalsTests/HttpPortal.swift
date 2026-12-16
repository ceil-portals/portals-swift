// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import CeilPortals
import Foundation

/// A portal over HTTP that runs inside the test process. Its `session` handles every request with
/// `PortalURLProtocol`, a `URLProtocol`, so no request leaves the process. The body of each request is unpacked and
/// passed to `core`, which exposes names over `medium`, on the ether of the request's visitor. The response carries
/// the newest frame that the core has sent on that ether since its last response, packed as text.
@MainActor final class HttpPortal {
  /// A request as the portal received it, and the body of its response, once it has one.
  final class Request {
    let url: URL?
    let method, contentType, authorization: String?
    let text: String
    var response: String?
    /// Whether the request was stopped before it had a response, which means that the ether cancelled it.
    var cancelled = false

    init(_ request: URLRequest, _ text: String) {
      url = request.url
      method = request.httpMethod
      contentType = request.value(forHTTPHeaderField: "Content-Type")
      authorization = request.value(forHTTPHeaderField: "Authorization")
      self.text = text
    }

    /// The frame that the request carries, or nil if its body is not a JSON object.
    var frame: [String: Any]? { (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] }
  }

  /// The portal's address, and the address that its redirects point to.
  let url = URL(string: "https://portal-\(UUID().uuidString.lowercased()).invalid/portal")!
  let redirectTarget = URL(string: "https://elsewhere-\(UUID().uuidString.lowercased()).invalid/portal")!
  let core = PortalsCore()
  let medium = PortalMedium()
  let session: URLSession
  /// Every request to either address, in the order of arrival.
  private(set) var requests: [Request] = []
  /// The number of requests in flight: started, and neither finished nor cancelled.
  private(set) var requestsInFlight = 0
  /// The statuses of the next responses, in order. A request that gets one of them is not passed to the core. A
  /// status from 300 to 399 redirects to `redirectTarget`, and 0 holds the request without a response until
  /// `release()` is called.
  var statuses: [Int] = []
  /// The names whose requests are held while the core has nothing to send. A request that carries the ended frame
  /// gets its response immediately.
  var heldNames: Set<String> = []
  /// The lengths of the next responses that carry a frame, in order. Each body is the frame's text, padded with
  /// spaces to that length. The frame's text is ASCII.
  var lengths: [Int] = []
  private var paused: [(load: PortalURLProtocol, request: Request)] = []  // held by a status 0
  private var visitors: [String: VisitorEther] = [:]  // keyed by the visitor's id
  private static var portals: [String: HttpPortal] = [:]  // keyed by the host of each address

  init() {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [PortalURLProtocol.self]
    session = URLSession(configuration: configuration)
    for address in [url, redirectTarget] { HttpPortal.portals[address.host!] = self }
  }

  /// The number of requests that are held until the core has something to send.
  var heldRequests: Int { visitors.values.filter { $0.held != nil }.count }

  /// The number of requests whose frame is the ended frame.
  var endedFrames: Int { requests.filter { $0.frame?["error"] != nil }.count }

  /// Responds to the requests that a status 0 holds, with `200` and an empty body.
  func release() {
    for (load, request) in paused { load.respond(200, to: request) }
    paused = []
  }

  fileprivate static func handle(_ load: PortalURLProtocol, _ body: Data) {
    guard let portal = portals[load.request.url?.host ?? ""] else { return load.respond(404, to: nil) }
    load.received = Request(load.request, String(decoding: body, as: UTF8.self))
    portal.handle(load, load.received!)
  }

  fileprivate static func stopped(_ load: PortalURLProtocol) {
    guard let portal = portals[load.request.url?.host ?? ""] else { return }
    portal.requestsInFlight -= 1
    if load.received?.response == nil { load.received?.cancelled = true }
    portal.paused.removeAll { $0.load === load }
    for visitor in portal.visitors.values where visitor.held?.load === load { visitor.held = nil }
  }

  private func handle(_ load: PortalURLProtocol, _ request: Request) {
    requests.append(request)
    requestsInFlight += 1
    if !statuses.isEmpty {
      let status = statuses.removeFirst()
      guard status != 0 else { return paused.append((load, request)) }
      return load.respond(status, to: request, location: (300..<400).contains(status) ? redirectTarget : nil)
    }
    guard request.url == url, let frame = JsonPackager.unpack(request.text), let id = request.frame?["from"] as? String
    else { return load.respond(200, to: request) }
    let visitor = visitors[id] ?? VisitorEther()
    visitors[id] = visitor
    if let receive = visitor.receive { receive(frame) } else { medium.arrived?(visitor, frame) }
    if let newest = visitor.newest {
      visitor.newest = nil
      let length = lengths.isEmpty ? 0 : lengths.removeFirst()
      load.respond(200, newest.padding(toLength: max(length, newest.utf8.count), withPad: " ", startingAt: 0), to: request)
    } else if heldNames.contains(request.frame?["to"] as? String ?? ""), request.frame?["error"] == nil {
      visitor.held = (load, request)
    } else {
      load.respond(200, to: request)
    }
  }
}

/// The medium that the portal's core exposes names over. Each visitor has its own ether.
@MainActor final class PortalMedium: PortalsMedium {
  fileprivate var arrived: (@MainActor (any PortalsEther, [UInt8]) -> Void)?

  func host(
    arrived: @escaping @MainActor (any PortalsEther, [UInt8]) -> Void, ended: @escaping @MainActor (String) -> Void
  ) {
    self.arrived = arrived
  }

  func unhost() {
    arrived = nil
  }
}

/// The ether of one visitor, on the portal's side. A frame that the core sends becomes the response to the held
/// request, if there is one. Otherwise it waits for the visitor's next request.
@MainActor private final class VisitorEther: PortalsEther {
  var receive: (@MainActor ([UInt8]) -> Void)?
  /// The newest frame that the core has sent since the last response, as text.
  var newest: String?
  var held: (load: PortalURLProtocol, request: HttpPortal.Request)?

  func attach(receive: @escaping @MainActor ([UInt8]) -> Void, ended: @escaping @MainActor (String) -> Void) {
    self.receive = receive
  }

  func send(_ frame: [UInt8]) {
    let text = JsonPackager.pack(frame)!
    guard let held else { return newest = text }
    self.held = nil
    held.load.respond(200, text, to: held.request)
  }

  func detach() {
    receive = nil
  }
}

/// One request to a portal in the test process, handled by the portal at the request's address. The URL loading
/// system calls it on a separate thread, and it responds on that thread.
final class PortalURLProtocol: URLProtocol, @unchecked Sendable {
  private var runLoop: CFRunLoop?
  /// The request as the portal received it. It is accessed only on the main actor.
  fileprivate var received: HttpPortal.Request?

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    runLoop = CFRunLoopGetCurrent()
    let body = request.httpBody ?? request.httpBodyStream.map(readAll) ?? Data()
    DispatchQueue.main.async { MainActor.assumeIsolated { HttpPortal.handle(self, body) } }
  }

  override func stopLoading() {
    DispatchQueue.main.async { MainActor.assumeIsolated { HttpPortal.stopped(self) } }
  }

  /// Responds with a status and a body. If `location` is set, it first reports to the URL loading system that the
  /// request was redirected there, with the same headers, as the system's HTTP loader does.
  @MainActor func respond(_ status: Int, _ text: String = "", to request: HttpPortal.Request?, location: URL? = nil) {
    request?.response = text
    let response = HTTPURLResponse(
      url: self.request.url!, statusCode: status, httpVersion: "HTTP/1.1",
      headerFields: location.map { ["Location": $0.absoluteString] })!
    var next = self.request
    next.url = location
    CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) { [self] in
      if location != nil { client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response) }
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: Data(text.utf8))
      client?.urlProtocolDidFinishLoading(self)
    }
    CFRunLoopWakeUp(runLoop)
  }
}

/// Reads a stream to its end.
private func readAll(_ stream: InputStream) -> Data {
  var data = Data(), chunk = [UInt8](repeating: 0, count: 4096)
  stream.open()
  defer { stream.close() }
  while case let count = stream.read(&chunk, maxLength: chunk.count), count > 0 { data.append(chunk, count: count) }
  return data
}
