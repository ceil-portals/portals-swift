// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

@testable import CeilPortals
import Foundation
import XCTest

/// Tests of what `PipeEther`, `UsbEther`, `ProgramEther` and `StdioEther` share: the frames that arrive, and the limits
/// on the frames that wait in each direction. The other end of the two pipes is played by the test.
@MainActor final class PipesTests: XCTestCase {
  /// `ended` is called after the frames that arrived before the other end closed.
  func testAnEmptyFrameThatArrivesIsSkipped() async {
    let end = OtherEnd()
    end.write([[], [], [1], [], [2, 3], []])
    end.closeOutput()
    await until { !end.reasons.isEmpty }
    XCTAssertEqual(end.received, [[1], [2, 3]])
    XCTAssertEqual(end.reasons, ["the other end closed"])
  }

  /// While the test does not wait, no frame is handled on the main queue.
  func testAtMost64ArrivedFramesWaitForTheMainQueueAndAllOfThemArriveInOrder() async {
    let end = OtherEnd(), frames = (0 ..< 1_000).map { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
    end.write(frames)
    for _ in 1 ... 500 where end.arrived < 64 { usleep(10_000) }
    usleep(50_000)
    XCTAssertEqual(end.arrived, 64)
    await until { end.received.count == frames.count }
    XCTAssertEqual(end.received, frames)
    end.closeOutput()
    await until { !end.reasons.isEmpty }
  }

  /// The first frame does not fit in the pipe, so the frames after it wait.
  func testTheEtherEndsWhen4096FramesWaitToBeWrittenAndDropsThem() async {
    let end = OtherEnd(), large = [UInt8](repeating: 7, count: 0xFFFF)
    end.pipes.send(large)
    for _ in 1 ... 500 where end.unwritten > 0 { usleep(10_000) }
    for _ in 1 ... 4_096 { end.pipes.send([1]) }
    XCTAssertEqual(end.unwritten, 4_096)
    await Task.yield()
    XCTAssertEqual(end.reasons, [])
    end.pipes.send([1])
    XCTAssertEqual(end.unwritten, 0)
    await until { !end.reasons.isEmpty }
    let start = ContinuousClock.now
    for _ in 1 ... 3 { end.pipes.close() }  // a core detaches the ether, which does not wait for the frames
    XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(400))
    XCTAssertEqual(end.readToEnd().count, 2 + large.count)  // the first frame, after its length
    XCTAssertEqual(end.reasons, ["the other end does not read"])
    end.closeOutput()
  }

  /// The first frame does not fit in the pipe, so the frames after it still wait when the ether ends.
  func testFramesSentBeforeTheOtherEndClosesItsOutputAreStillWritten() async {
    let end = OtherEnd()
    for frame in [[UInt8](repeating: 7, count: 0xFFFF), [1], [2, 3]] { end.pipes.send(frame) }
    end.closeOutput()
    await until { !end.reasons.isEmpty }
    XCTAssertEqual(end.reasons, ["the other end closed"])
    XCTAssertEqual(Array(end.readToEnd().suffix(7)), [0, 1, 1, 0, 2, 2, 3])
  }

  #if os(macOS)
  /// The program has written a line to its standard error, which is the reason only if the program exits.
  func testAProgramThatDoesNotReadEndsItsEtherWithThatReason() async throws {
    let ether = ProgramEther(command: "/bin/sh", arguments: ["-c", "echo ready >&2; exec sleep 5"])
    var reasons: [String] = []
    try ether.attach(receive: { _ in }, ended: { reasons.append($0) })
    ether.send([UInt8](repeating: 7, count: 0xFFFF))
    for _ in 0 ... 4_096 { ether.send([1]) }
    await until { !reasons.isEmpty }
    ether.detach()
    XCTAssertEqual(reasons, ["the other end does not read"])
    try await Task.sleep(for: .milliseconds(700))  // the program is terminated half a second after the detach
  }
  #endif
}

/// The other end of two pipes, and the `Pipes` between them and the test.
@MainActor private final class OtherEnd {
  private(set) var pipes: Pipes!
  /// The frames that arrived, and the reasons that `ended` was called with.
  private(set) var received: [[UInt8]] = [], reasons: [String] = []
  /// The ends that the test reads from and writes to.
  private let input, output: Int32

  init() {
    var toTest: [Int32] = [-1, -1], fromTest: [Int32] = [-1, -1]
    guard pipe(&toTest) == 0, pipe(&fromTest) == 0 else { fatalError("no pipes") }
    (input, output) = (toTest[0], fromTest[1])
    _ = fcntl(fromTest[0], F_SETFL, O_NONBLOCK)
    _ = fcntl(toTest[1], F_SETNOSIGPIPE, 1)
    pipes = Pipes(
      input: fromTest[0], output: toTest[1], otherEndOpen: true, receive: { [weak self] in self?.received.append($0) },
      ended: { [weak self] in self?.reasons.append($0) })
    let pipes = pipes!
    Thread { pipes.readFrames() }.start()
  }

  deinit {
    close(input)
  }

  /// How many arrived frames wait for the main queue.
  var arrived: Int { pipes.lock.withLock { pipes.arrived } }
  /// How many frames wait to be written.
  var unwritten: Int { pipes.lock.withLock { pipes.unwritten.count } }

  /// Writes the frames, each after its length. They must fit in the pipe.
  func write(_ frames: [[UInt8]]) {
    let bytes = frames.flatMap { [UInt8($0.count >> 8), UInt8($0.count & 0xFF)] + $0 }
    XCTAssertEqual(Darwin.write(output, bytes, bytes.count), bytes.count)
  }

  func closeOutput() {
    close(output)
  }

  /// Returns the bytes that `pipes` has written, once it has closed its end.
  func readToEnd() -> [UInt8] {
    var bytes: [UInt8] = [], chunk = [UInt8](repeating: 0, count: 1 << 16), count = 0
    repeat {
      count = read(input, &chunk, chunk.count)
      bytes += chunk[..<max(count, 0)]
    } while count > 0
    return bytes
  }
}
