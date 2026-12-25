// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import Foundation

/// An ether to a program on this computer, over two named pipes. Each frame is prefixed with its length
/// as a 2-byte big-endian integer. An empty frame that arrives is skipped.
///
/// At most 64 arrived frames wait for the main actor. While that many wait, the ether reads nothing more. At most 4,096
/// frames wait to be written: one more ends the ether, with the reason `the other end does not read`.
@MainActor public final class PipeEther: PortalsEther {
  private let toProgram, fromProgram: String
  private var pipes: Pipes?  // while attached

  /// Creates an ether over two named pipes. Both are opened when the core attaches the ether.
  ///
  /// - Parameters:
  ///   - toProgram: The named pipe the program reads from.
  ///   - fromProgram: The named pipe the program writes to.
  public init(toProgram: String, fromProgram: String) {
    self.toProgram = toProgram
    self.fromProgram = fromProgram
  }

  public func attach(
    receive: @escaping @MainActor ([UInt8]) -> Void, ended: @escaping @MainActor (String) -> Void
  ) throws {
    let input = try openPipe(fromProgram, O_RDONLY)
    let output: Int32
    do {
      output = try openPipe(toProgram, O_WRONLY)
    } catch {
      Darwin.close(input)
      throw error
    }
    _ = fcntl(output, F_SETFL, fcntl(output, F_GETFL) & ~O_NONBLOCK)
    _ = fcntl(output, F_SETNOSIGPIPE, 1)  // a program that has gone away cannot terminate the application
    let pipes = Pipes(input: input, output: output, receive: receive, ended: ended)
    self.pipes = pipes
    Thread { pipes.readFrames() }.start()
  }

  public func send(_ frame: [UInt8]) {
    pipes?.send(frame)
  }

  public func detach() {
    pipes?.close()
    pipes = nil
  }
}

/// An ether to a device on a USB serial port, over the single port in raw mode, using the same framing and the same
/// limits as `PipeEther`: each frame is prefixed with its length as a 2-byte big-endian integer.
@MainActor public final class UsbEther: PortalsEther {
  private let port: String
  private var pipes: Pipes?  // while attached

  /// Creates an ether over a USB serial port.
  ///
  /// - Parameter port: A path such as `/dev/cu.usbmodem1101`, or the beginning of a name in `/dev` after
  ///   `cu.`, such as `usbmodem`. The first port that matches is opened.
  public init(port: String) {
    self.port = port
  }

  public func attach(
    receive: @escaping @MainActor ([UInt8]) -> Void, ended: @escaping @MainActor (String) -> Void
  ) throws {
    let path = try usbPort(port)
    let input = open(path, O_RDONLY | O_NOCTTY | O_NONBLOCK)
    guard input >= 0 else { throw PortalError(code: "failed", message: "\(path): \(String(cString: strerror(errno)))") }
    var settings = termios()
    _ = tcgetattr(input, &settings)
    cfmakeraw(&settings)
    settings.c_cflag |= tcflag_t(CLOCAL | CREAD)
    _ = tcsetattr(input, TCSANOW, &settings)
    let output = open(path, O_WRONLY | O_NOCTTY | O_NONBLOCK)
    guard output >= 0 else {
      let error = errno
      Darwin.close(input)
      throw PortalError(code: "failed", message: "\(path): \(String(cString: strerror(error)))")
    }
    _ = fcntl(output, F_SETFL, fcntl(output, F_GETFL) & ~O_NONBLOCK)
    _ = fcntl(output, F_SETNOSIGPIPE, 1)
    let pipes = Pipes(input: input, output: output, receive: receive, ended: ended)
    self.pipes = pipes
    Thread { pipes.readFrames() }.start()
  }

  public func send(_ frame: [UInt8]) {
    pipes?.send(frame)
  }

  public func detach() {
    pipes?.close()
    pipes = nil
  }
}

/// Returns a USB port's path: `port` unchanged if it begins with `/`, otherwise the path of the first
/// entry in `/dev` whose name begins with `cu.` followed by `port`.
private func usbPort(_ port: String) throws -> String {
  if port.hasPrefix("/") { return port }
  let names = (try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []
  guard let name = names.filter({ $0.hasPrefix("cu." + port) }).sorted().first else {
    throw PortalError(code: "failed", message: "no USB port named \(port) was found: is the device plugged in?")
  }
  return "/dev/" + name
}

/// Opens a named pipe without waiting.
private func openPipe(_ path: String, _ mode: Int32) throws -> Int32 {
  var info = stat()
  guard stat(path, &info) == 0 else { throw PortalError(code: "failed", message: "\(path) does not exist") }
  guard info.st_mode & S_IFMT == S_IFIFO else { throw PortalError(code: "failed", message: "\(path) is not a named pipe") }
  let opened = open(path, mode | O_NONBLOCK)
  let error = errno
  if opened >= 0 { return opened }
  if error == ENXIO { throw PortalError(code: "gone", message: "nothing reads \(path): start the program first") }
  throw PortalError(code: "failed", message: "\(path): \(String(cString: strerror(error)))")
}

/// How many arrived frames can wait for the main queue. While that many wait, the reading thread reads nothing more,
/// and the other end has to wait.
private let maxArrived = 64

/// How many frames can wait to be written. At the end of a run of the main actor, the core sends at most one frame for
/// each connection, and the queue of a connection has space for about 2,000 calls that are not acknowledged. So the
/// calls of one connection do not reach this limit, even if each of them is made in a separate run before the other end
/// reads the first frame.
private let maxUnwritten = 4_096

/// The reason that an ether ends with when a frame is sent while `maxUnwritten` frames wait to be written.
let notReading = "the other end does not read"

/// The two ends, shared by the thread that reads and the queue that writes. Only the thread closes the
/// reading end, and it reads regardless of what `poll` reports: on macOS, `poll` never reports that the
/// writer of a named pipe has closed it, only a read does, and a close waits for a read in progress on the
/// same end. A reading end that `close` releases is non-blocking, so that the thread notices the close.
/// The application's own standard input may block: only the end of that input stops the thread.
final class Pipes: @unchecked Sendable {
  let input, output: Int32
  let otherEndOpen: Bool  // the other end is open already: a zero-byte read means it was closed
  let receive: @MainActor ([UInt8]) -> Void
  let ended: @MainActor (String) -> Void
  let writes = DispatchQueue(label: "PipeEther")
  let lock = NSCondition()  // signalled when an arrived frame stops waiting
  var closed = false, endReason: String?  // `endReason` is why the ether ended on its own; guarded by `lock`
  private(set) var arrived = 0  // how many arrived frames wait for the main queue; guarded by `lock`
  private(set) var unwritten: [[UInt8]] = []  // the frames that wait to be written; guarded by `lock`
  var shut = false  // the writing end is closed; used on `writes` only

  init(
    input: Int32, output: Int32, otherEndOpen: Bool = false, receive: @escaping @MainActor ([UInt8]) -> Void,
    ended: @escaping @MainActor (String) -> Void
  ) {
    self.input = input
    self.output = output
    self.otherEndOpen = otherEndOpen
    self.receive = receive
    self.ended = ended
  }

  /// Reads frames until the other end goes away or the ether is detached, then closes the reading end.
  func readFrames() {
    defer { Darwin.close(input) }
    var buffer: [UInt8] = [], chunk = [UInt8](repeating: 0, count: 1 << 16)
    var started = otherEndOpen
    let opening = DispatchTime.now() + .seconds(3)  // how long the program has to open its end
    while !lock.withLock({ closed || endReason != nil }) {
      var ready = pollfd(fd: input, events: Int16(POLLIN), revents: 0)
      _ = poll(&ready, 1, 100)  // returns when bytes arrive, or after 100 ms
      let count = chunk.withUnsafeMutableBytes { Darwin.read(input, $0.baseAddress, $0.count) }
      if count < 0 && (errno == EAGAIN || errno == EINTR) { continue }
      if count == 0 && !started && DispatchTime.now() < opening {  // the program has not opened its end yet
        usleep(20_000)
        continue
      }
      guard count > 0 else { return end("the other end closed") }
      started = true
      buffer += chunk[..<count]
      var at = 0
      while buffer.count - at >= 2 {
        let length = Int(buffer[at]) << 8 | Int(buffer[at + 1])
        guard buffer.count - at - 2 >= length else { break }
        let frame = Array(buffer[at + 2 ..< at + 2 + length])
        at += 2 + length
        // An empty frame passed to `receive` would make the core resend what is not acknowledged on the ether.
        if !frame.isEmpty { pass(frame) }
      }
      buffer.removeFirst(at)
    }
  }

  /// Passes an arrived frame to `receive` on the main queue. Waits first while `maxArrived` frames wait there.
  private func pass(_ frame: [UInt8]) {
    lock.withLock {
      while arrived == maxArrived { lock.wait() }
      arrived += 1
    }
    DispatchQueue.main.async { [self] in
      lock.withLock {
        arrived -= 1
        lock.signal()
      }
      MainActor.assumeIsolated { receive(frame) }
    }
  }

  /// Writes the frame, prefixed with its length, complete and in order, off the main thread. If `maxUnwritten` frames
  /// wait already, the ether ends instead, and none of them is written.
  func send(_ frame: [UInt8]) {
    guard frame.count <= 0xFFFF else { return }  // the length is two bytes
    let bytes = [UInt8(frame.count >> 8), UInt8(frame.count & 0xFF)] + frame
    let isFull = lock.withLock {
      let isFull = unwritten.count == maxUnwritten
      if isFull { unwritten = [] } else { unwritten.append(bytes) }
      return isFull
    }
    if isFull { return end(notReading) }
    writes.async { [self] in
      guard let bytes = lock.withLock({ unwritten.isEmpty ? nil : unwritten.removeFirst() }) else { return }
      var at = 0
      while !shut && at < bytes.count {
        let count = bytes[at...].withUnsafeBytes { Darwin.write(output, $0.baseAddress, $0.count) }
        if count > 0 {
          at += count
        } else if count < 0 && errno == EINTR {
          continue
        } else {
          return end("the other end closed")
        }
      }
    }
  }

  /// Frames sent before are still written, then the writing end is closed; the thread closes the reading
  /// end. The wait for those frames is at most 200 ms. There is no wait if the ether has ended because the other end
  /// does not read.
  func close() {
    let reason = lock.withLock {
      closed = true
      return endReason
    }
    if reason == notReading { return }
    let done = DispatchSemaphore(value: 0)
    writes.async { [self] in
      shutOutput()
      done.signal()
    }
    _ = done.wait(timeout: .now() + .milliseconds(200))
  }

  /// Called when the ether ends on its own. `ended` is called once, and not after a detach.
  private func end(_ reason: String) {
    let first = lock.withLock { () -> Bool in
      defer { endReason = endReason ?? reason }
      return endReason == nil
    }
    guard first else { return }
    writes.async { [self] in shutOutput() }
    DispatchQueue.main.async { [self] in
      MainActor.assumeIsolated { if !lock.withLock({ closed }) { ended(reason) } }
    }
  }

  private func shutOutput() {
    if !shut { Darwin.close(output) }
    shut = true
  }
}
