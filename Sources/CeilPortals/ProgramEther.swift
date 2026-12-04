// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

#if os(macOS)
import Foundation

/// An ether to a program this side starts, such as `ssh` running a command on another computer: the frames of
/// `PipeEther`, each behind its length in two bytes, high byte first, over the program's standard input and
/// output. Each line the program writes on its standard error is written on this program's standard error as it
/// comes, and when the program ends by itself, the reason given is the last of them that is not blank.
@MainActor public final class ProgramEther: PortalsEther {
  private let command: String
  private let arguments: [String]
  private let environment: [String: String]
  private var run: Run?  // while attached

  /// `command`: the program's path, or a name with no `/` in it, which is looked for in the `PATH` the program
  /// gets, the one `environment` gives, else the app's own: the first executable file of that name is the program.
  /// The program is started when the core attaches the ether, and ended when the core detaches it. `environment`,
  /// when not empty, is given on top of the app's own environment, these winning; otherwise the program inherits
  /// the app's environment as it is.
  public init(command: String, arguments: [String] = [], environment: [String: String] = [:]) {
    self.command = command
    self.arguments = arguments
    self.environment = environment
  }

  public func attach(
    receive: @escaping @MainActor ([UInt8]) -> Void, ended: @escaping @MainActor (String) -> Void
  ) throws {
    let paths = (environment["PATH"] ?? ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
    let found = command.contains("/") ? command : paths.map { "\($0)/\(command)" }.first { path in
      var info = stat()
      return stat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && access(path, X_OK) == 0
    }
    guard let found else { throw unstarted("it is not in PATH") }
    // Two pipes of this side's own, so that each end has one owner: the program gets one end of each, and the
    // reader and the writer of `Pipes` the other.
    var toProgram: [Int32] = [-1, -1], fromProgram: [Int32] = [-1, -1]
    guard pipe(&toProgram) == 0 else { throw unstarted(String(cString: strerror(errno))) }
    guard pipe(&fromProgram) == 0 else {
      let why = String(cString: strerror(errno))
      Darwin.close(toProgram[0])
      Darwin.close(toProgram[1])
      throw unstarted(why)
    }
    let input = fromProgram[0], output = toProgram[1]
    // The program does not inherit this side's ends: its input ends when this side closes `output`.
    _ = fcntl(input, F_SETFD, FD_CLOEXEC)
    _ = fcntl(output, F_SETFD, FD_CLOEXEC)
    _ = fcntl(input, F_SETFL, fcntl(input, F_GETFL) | O_NONBLOCK)
    _ = fcntl(output, F_SETNOSIGPIPE, 1)  // a program that went away cannot end the app

    let process = Process()
    let itsInput = FileHandle(fileDescriptor: toProgram[0], closeOnDealloc: true)
    let itsOutput = FileHandle(fileDescriptor: fromProgram[1], closeOnDealloc: true)
    let itsErrors = Pipe()
    process.executableURL = URL(fileURLWithPath: found)
    process.arguments = arguments
    if !environment.isEmpty {
      process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
    }
    process.standardInput = itsInput
    process.standardOutput = itsOutput
    process.standardError = itsErrors
    do {
      try process.run()
    } catch {
      Darwin.close(input)
      Darwin.close(output)
      throw unstarted(error.localizedDescription)
    }
    // The program holds its own copies of its ends now.
    try? itsInput.close()
    try? itsOutput.close()

    // Read to the end, so that a program that says a lot on its standard error is never stopped by a full pipe.
    let said = ErrorLines()
    itsErrors.fileHandleForReading.readabilityHandler = { handle in
      let chunk = handle.availableData
      if chunk.isEmpty { handle.readabilityHandler = nil }
      said.heard(chunk)
    }

    let run = Run(process: process)
    run.pipes = Pipes(
      input: input, output: output, otherEndOpen: true, receive: receive,
      ended: { [weak self, weak run] reason in
        // The program's output ended. Its last words may still be on their way: it is given a moment to end.
        Task { @MainActor in
          for _ in 0..<20 where process.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
          try? await Task.sleep(for: .milliseconds(50))
          guard let self, let run, self.run === run else { return }  // detached meanwhile: nobody is told
          ended(said.line ?? reason)
        }
      })
    self.run = run
    let pipes = run.pipes!
    Thread { pipes.readFrames() }.start()
  }

  public func send(_ frame: [UInt8]) {
    run?.pipes.send(frame)
  }

  public func detach() {
    guard let run else { return }
    self.run = nil
    run.pipes.close()  // what was sent before still leaves, then the program's input ends
    let process = run.process
    // A program that does not end with its input is ended.
    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(500)) {
      if process.isRunning { process.terminate() }
    }
  }

  private func unstarted(_ why: String) -> PortalError {
    PortalError(code: "failed", message: "\(command) could not be started: \(why)")
  }
}

/// A program that runs, and the two ends this side holds.
@MainActor private final class Run {
  let process: Process
  var pipes: Pipes!

  init(process: Process) { self.process = process }
}

/// What a program writes on its standard error, read as it comes: each line is written on this program's standard
/// error, its bytes as they are and a newline, and the last that is not blank is kept, trimmed.
private final class ErrorLines: @unchecked Sendable {
  private let lock = NSLock()
  private var pending: [UInt8] = []
  private var last: String?

  /// `chunk` is empty at the end, where a line with no newline after it is whole.
  func heard(_ chunk: Data) {
    lock.withLock {
      pending += chunk
      if chunk.isEmpty && !pending.isEmpty { pending.append(0x0A) }
      while let end = pending.firstIndex(of: 0x0A) {
        try? FileHandle.standardError.write(contentsOf: pending[...end])
        let line = String(decoding: pending[..<end], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if !line.isEmpty { last = line }
        pending.removeFirst(end + 1)
      }
    }
  }

  /// The last line that is not blank, a line with no newline after it yet included.
  var line: String? {
    lock.withLock {
      let rest = String(decoding: pending, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
      return rest.isEmpty ? last : rest
    }
  }
}
#endif
