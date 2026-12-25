// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import CeilPortals
import Foundation

/// A portal over HTTP that runs inside the test process. Its `session` handles every request with
/// `PortalURLProtocol`, a `URLProtocol`, so no request leaves the process. The portal reads and writes frames in one
/// format, and responds with `415` to a request whose `Content-Type` is not that format's. The body of each other
/// request is unpacked and passed to `core`, which exposes names over `medium`, on the ether of the request's
/// visitor. The response carries the newest frame that the core has sent on that ether since the request arrived,
/// packed in the portal's format.
@MainActor final class HttpPortal {
  /// A request as the portal received it, and the body of its response, once it has one.
  final class Request {
    let url: URL?
    let method, contentType, authorization: String?
    let body: Data
    /// The body as the core reads it: in the JSON format, the frame unpacked from the text, or nil if the text is not
    /// a frame; in the CBOR format, the body unchanged.
    let bytes: [UInt8]?
    /// The frame that the request carries, as a JSON object, or nil if the body is not a frame in the portal's format.
    let frame: [String: Any]?
    /// The body of the response, decoded as UTF-8.
    var response: String?
    /// Whether the request was stopped before it had a response: the ether cancelled it, or it timed out.
    var cancelled = false

    init(_ request: URLRequest, _ body: Data, _ format: HttpEther.Format) {
      url = request.url
      method = request.httpMethod
      contentType = request.value(forHTTPHeaderField: "Content-Type")
      authorization = request.value(forHTTPHeaderField: "Authorization")
      self.body = body
      bytes = format == .cbor ? [UInt8](body) : JsonPackager.unpack(String(decoding: body, as: UTF8.self))
      frame = bytes.flatMap(JsonPackager.pack).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) }
        as? [String: Any]
    }

    /// The body, decoded as UTF-8.
    var text: String { String(decoding: body, as: UTF8.self) }
  }

  /// The portal's address, and the address that its redirects point to.
  let url = URL(string: "https://portal-\(UUID().uuidString.lowercased()).invalid/portal")!
  let redirectTarget = URL(string: "https://elsewhere-\(UUID().uuidString.lowercased()).invalid/portal")!
  let format: HttpEther.Format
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
  /// The lengths of the next responses that carry a frame, in order. Each body is the packed frame, padded with
  /// spaces to that length.
  var lengths: [Int] = []
  private var paused: [(load: PortalURLProtocol, request: Request)] = []  // held by a status 0
  private var visitors: [String: VisitorEther] = [:]  // keyed by the visitor's id
  private static var portals: [String: HttpPortal] = [:]  // keyed by the host of each address

  /// Creates a portal that reads and writes frames in `format`.
  init(format: HttpEther.Format = .json) {
    self.format = format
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
    load.received = Request(load.request, body, portal.format)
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
    guard request.contentType == (format == .cbor ? "application/cbor" : "application/json") else {
      return load.respond(415, to: request)
    }
    guard request.url == url, let frame = request.bytes, let id = request.frame?["from"] as? String
    else { return load.respond(200, to: request) }
    let visitor = visitors[id] ?? VisitorEther(format)
    visitors[id] = visitor
    visitor.newest = nil
    if let receive = visitor.receive { receive(frame) } else { medium.arrived?(visitor, frame) }
    // The core sends its response at the end of the run, which is before this block runs.
    DispatchQueue.main.async { MainActor.assumeIsolated { self.respond(load, request, visitor) } }
  }

  /// Responds with the newest frame that the core has sent to the visitor. If there is none, the request is held, or
  /// gets an empty body.
  private func respond(_ load: PortalURLProtocol, _ request: Request, _ visitor: VisitorEther) {
    guard !request.cancelled else { return }
    if let newest = visitor.newest {
      visitor.newest = nil
      let length = lengths.isEmpty ? 0 : lengths.removeFirst()
      load.respond(200, newest + Data(repeating: UInt8(ascii: " "), count: max(0, length - newest.count)), to: request)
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
/// request, if there is one, or to the request that is being handled. Otherwise it is dropped.
@MainActor private final class VisitorEther: PortalsEther {
  let format: HttpEther.Format
  let onlyResponds = true
  var receive: (@MainActor ([UInt8]) -> Void)?
  /// The newest frame that the core has sent since the last request arrived, packed in the portal's format.
  var newest: Data?
  var held: (load: PortalURLProtocol, request: HttpPortal.Request)?

  init(_ format: HttpEther.Format) {
    self.format = format
  }

  func attach(receive: @escaping @MainActor ([UInt8]) -> Void, ended: @escaping @MainActor (String) -> Void) {
    self.receive = receive
  }

  func send(_ frame: [UInt8]) {
    let body = format == .cbor ? Data(frame) : Data(JsonPackager.pack(frame)!.utf8)
    guard let held else { return newest = body }
    self.held = nil
    held.load.respond(200, body, to: held.request)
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
  @MainActor func respond(_ status: Int, _ body: Data = Data(), to request: HttpPortal.Request?, location: URL? = nil) {
    request?.response = String(decoding: body, as: UTF8.self)
    let response = HTTPURLResponse(
      url: self.request.url!, statusCode: status, httpVersion: "HTTP/1.1",
      headerFields: location.map { ["Location": $0.absoluteString] })!
    var next = self.request
    next.url = location
    CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) { [self] in
      if location != nil { client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response) }
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: body)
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
