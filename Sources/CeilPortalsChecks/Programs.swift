// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

// The tests of programs: a program this side starts is found in PATH; this program is started again as the
// program of another, exposing over its own standard input and output, with its standard error forwarded; and
// this program is started once more as a program that only waits for its standard input to end.
import CeilPortals
import Foundation

/// The argument that makes this program the copy that `startedByAnother` starts.
let startedCopy = "--started-copy"
/// The argument that makes this program the copy that `idleUntilInputEnds` starts.
let idleCopy = "--idle-copy"

// What the started copy writes to its standard error, in order: a line it prints, a line it writes there itself,
// and a line once its input has ended.
private let printed = "a line the started program printed"
private let written = "a line the started program wrote on its standard error"
private let lastWords = "the started program's input ended"

/// A command without a `/` is looked up in PATH.
@MainActor func foundInPath() async {
  let core = PortalsCore(), nowhere = "ceil-portals-no-program-has-this-name"
  check(
    "ProgramEther: a program found in PATH, which ends at once",
    await outcome { try await core.enter("greeter", over: ProgramEther(command: "true")) }, "gone: the other end closed")
  check(
    "ProgramEther: a name no program in PATH has",
    await outcome { try await core.enter("greeter", over: ProgramEther(command: nowhere)) },
    "failed: \(nowhere) could not be started: it is not in PATH")
}

/// This program, started again: the copy exposes `greeter` over `StdioEther`. This side enters it over `ProgramEther`,
/// calls `hello` and leaves, while its own standard error goes into a pipe, to capture what is forwarded to it.
@MainActor func startedByAnother() async {
  var errors: [Int32] = [-1, -1]
  guard pipe(&errors) == 0 else { return check("StdioEther: a pipe for this program's standard error", "none", "one") }
  _ = fcntl(errors[0], F_SETFL, O_NONBLOCK)
  let standardError = dup(STDERR_FILENO)
  _ = dup2(errors[1], STDERR_FILENO)
  Darwin.close(errors[1])
  var heard: [UInt8] = [], chunk = [UInt8](repeating: 0, count: 1024)
  /// What has arrived on this program's standard error so far.
  func hear() -> String {
    var count = read(errors[0], &chunk, chunk.count)
    while count > 0 {
      heard += chunk[..<count]
      count = read(errors[0], &chunk, chunk.count)
    }
    return String(decoding: heard, as: UTF8.self)
  }

  let core = PortalsCore()
  let greeting = await outcome {
    let copy = ProgramEther(command: Bundle.main.executablePath ?? "", arguments: [startedCopy])
    let greeter = try await core.enter("greeter", over: copy, timeout: .seconds(5))
    defer { greeter.close() }
    return try await greeter.call("hello", timeout: .seconds(5))
  }
  await until { hear().contains(lastWords) }
  _ = dup2(standardError, STDERR_FILENO)
  Darwin.close(standardError)
  let lines = hear().split(separator: "\n")
  Darwin.close(errors[0])
  try? FileHandle.standardError.write(contentsOf: heard)  // shown as it would have been
  check("StdioEther: a call into a program another started", greeting, #""hello""#)
  check(
    "ProgramEther: the started program's standard error, passed on, with what it printed",
    lines.prefix(2).joined(separator: " / "), "\(printed) / \(written)")
  check("StdioEther: the started program ends by itself once its input has ended", lines.dropFirst(2).joined(), lastWords)
}

/// This program as the copy that `startedByAnother` starts. It never returns.
@MainActor func runAsStartedCopy() async -> Never {
  let core = PortalsCore(), parent = StdioEther()
  do {
    try core.expose("greeter", over: parent, allow: .everyone, actions: ["hello": { _, _ in "hello" }])
  } catch {
    fputs("\(error)\n", stderr)
    exit(1)
  }
  print(printed)
  fputs(written + "\n", stderr)
  await parent.ended()
  fputs(lastWords + "\n", stderr)
  exit(0)
}

/// This program, started again with a standard input that has already ended: the copy exposes and enters nothing,
/// and only waits for its input to end.
@MainActor func idleUntilInputEnds() async {
  let copy = Process(), errors = Pipe()
  copy.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? "")
  copy.arguments = [idleCopy]
  copy.standardInput = FileHandle.nullDevice
  copy.standardError = errors
  do { try copy.run() } catch { return check("StdioEther: this program, started again", "\(error)", "started") }
  await until { !copy.isRunning }
  let ended = !copy.isRunning
  if !ended { copy.terminate() }
  let said = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
  check(
    "StdioEther: a program that exposed and entered nothing is told that its input ended",
    ended ? said.trimmingCharacters(in: .newlines) : "still waiting after five seconds", lastWords)
}

/// This program as the copy that `idleUntilInputEnds` starts. It never returns.
@MainActor func runAsIdleCopy() async -> Never {
  await StdioEther().ended()
  fputs(lastWords + "\n", stderr)
  exit(0)
}
