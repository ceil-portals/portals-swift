// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import Foundation

/// An ether to a program on this computer over two named pipes. Each frame goes behind its length in
/// two bytes, high byte first.
@MainActor public final class PipeEther: PortalsEther {
  private let toProgram, fromProgram: String
  private var pipes: Pipes?  // while attached

  /// `toProgram`: the named pipe the program reads from. `fromProgram`: the one it writes to. Both are
  /// opened when the core attaches the ether.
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
    _ = fcntl(output, F_SETNOSIGPIPE, 1)  // a program that went away cannot end the app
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

/// An ether to a device on a USB serial port: the frames of `PipeEther`, each behind its
/// length in two bytes, high byte first, over the one port in raw mode.
@MainActor public final class UsbEther: PortalsEther {
  private let port: String
  private var pipes: Pipes?  // while attached

  /// `port`: a path such as `/dev/cu.usbmodem1101`, or the beginning of a name in `/dev` after `cu.`, such
  /// as `usbmodem`: the first port that matches is opened.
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

/// A USB port's path: as given when it begins with `/`, else the first in `/dev` whose name begins with `cu.`
/// and the given beginning.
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

/// The two ends, shared by the thread that reads and the queue that writes. Only the thread closes the
/// reading end, and it reads whatever `poll` says: on macOS `poll` never says that the writer of a named
/// pipe left, only a read does, and a close waits for a read that is under way on the same end. A reading
/// end that `close` lets go does not block, so that the thread sees it go. This program's own standard
/// input may block: nothing lets it go but its end.
final class Pipes: @unchecked Sendable {
  let input, output: Int32
  let otherEndOpen: Bool  // the other side has its end open already: a read of nothing is its end
  let receive: @MainActor ([UInt8]) -> Void
  let ended: @MainActor (String) -> Void
  let writes = DispatchQueue(label: "PipeEther")
  let lock = NSLock()
  var closed = false, over = false  // under `lock`
  var shut = false  // the writing end is closed: on `writes` only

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

  /// Reads frames until the program goes away or the ether is detached, then closes the reading end.
  func readFrames() {
    defer { Darwin.close(input) }
    var buffer: [UInt8] = [], chunk = [UInt8](repeating: 0, count: 1 << 16)
    var started = otherEndOpen
    let opening = DispatchTime.now() + .seconds(3)  // how long the program has to open its end
    while !lock.withLock({ closed || over }) {
      var ready = pollfd(fd: input, events: Int16(POLLIN), revents: 0)
      _ = poll(&ready, 1, 100)  // ends when bytes come, or after 100 ms
      let count = chunk.withUnsafeMutableBytes { Darwin.read(input, $0.baseAddress, $0.count) }
      if count < 0 && (errno == EAGAIN || errno == EINTR) { continue }
      if count == 0 && !started && DispatchTime.now() < opening {  // the program has not opened its end yet
        usleep(20_000)
        continue
      }
      guard count > 0 else { return end("the program went away") }
      started = true
      buffer += chunk[..<count]
      var at = 0
      while buffer.count - at >= 2 {
        let length = Int(buffer[at]) << 8 | Int(buffer[at + 1])
        guard buffer.count - at - 2 >= length else { break }
        let frame = Array(buffer[at + 2 ..< at + 2 + length])
        at += 2 + length
        DispatchQueue.main.async { MainActor.assumeIsolated { self.receive(frame) } }
      }
      buffer.removeFirst(at)
    }
  }

  /// Writes the frame behind its length, whole and in order, off the main thread.
  func send(_ frame: [UInt8]) {
    guard frame.count <= 0xFFFF else { return }  // the length has two bytes
    let bytes = [UInt8(frame.count >> 8), UInt8(frame.count & 0xFF)] + frame
    writes.async { [self] in
      var at = 0
      while !shut && at < bytes.count {
        let count = bytes[at...].withUnsafeBytes { Darwin.write(output, $0.baseAddress, $0.count) }
        if count > 0 {
          at += count
        } else if count < 0 && errno == EINTR {
          continue
        } else {
          return end("the program went away")
        }
      }
    }
  }

  /// Frames sent before still leave, then the writing end closes; the thread closes the reading end.
  /// The wait for the frames is 200 ms at most.
  func close() {
    lock.withLock { closed = true }
    let done = DispatchSemaphore(value: 0)
    writes.async { [self] in
      shutOutput()
      done.signal()
    }
    _ = done.wait(timeout: .now() + .milliseconds(200))
  }

  /// The ether ended by itself. It is told once, and not after a detach.
  private func end(_ reason: String) {
    let first = lock.withLock { () -> Bool in
      defer { over = true }
      return !over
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
