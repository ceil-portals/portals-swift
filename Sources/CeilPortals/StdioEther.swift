// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

#if os(macOS)
import Foundation

/// An ether and a medium to whoever started this program, over the program's own standard input and output: the
/// frames of `PipeEther`, each behind its length in two bytes, high byte first, read from standard input and written
/// to standard output. A program exposes names over it, for that one far side to enter, and enters names over it. A
/// program makes one: two would share its standard input.
///
/// From the first `attach`, `host` or `ended` on, standard output carries frames and nothing else: what the program
/// itself writes there, such as with `print`, goes to its standard error, a line at a time. A detach keeps both
/// streams: a later frame comes to the core that hosts over the medium, when one does, and another visit can begin.
/// When standard input ends, every connection on it ends with `gone` and `the standard input ended`, and the medium
/// ends: the core takes back the names exposed over it. `who` is empty.
@MainActor public final class StdioEther: PortalsEther, PortalsMedium {
  private var pipes: Pipes?  // from the first attach, host or ended on
  private var attached: (receive: @MainActor ([UInt8]) -> Void, ended: @MainActor (String) -> Void)?
  private var hosted: (arrived: @MainActor (any PortalsEther, [UInt8]) -> Void, ended: @MainActor (String) -> Void)?
  private var over = false  // standard input ended
  private var waiting: [CheckedContinuation<Void, Never>] = []

  public init() {}

  /// Returns once this program's standard input has ended: whoever started the program let it go. In a program that
  /// has exposed and entered nothing over it, it takes standard input and output as the first `attach` or `host`
  /// does.
  public func ended() async {
    try? take()
    if !over { await withCheckedContinuation { waiting.append($0) } }
  }

  public func attach(
    receive: @escaping @MainActor ([UInt8]) -> Void, ended: @escaping @MainActor (String) -> Void
  ) throws {
    try take()
    attached = (receive, ended)
  }

  public func send(_ frame: [UInt8]) {
    pipes?.send(frame)
  }

  public func detach() {
    attached = nil
  }

  public func host(
    arrived: @escaping @MainActor (any PortalsEther, [UInt8]) -> Void, ended: @escaping @MainActor (String) -> Void
  ) throws {
    try take()
    hosted = (arrived, ended)
  }

  public func unhost() {
    hosted = nil
  }

  /// Takes standard input and output, the first time. The frames leave through a copy of standard output of their
  /// own, and standard output itself points at standard error from now on, written a line at a time.
  private func take() throws {
    if over { throw PortalError(code: "gone", message: inputEnded) }
    guard pipes == nil else { return }
    let input = fcntl(STDIN_FILENO, F_DUPFD_CLOEXEC, 0), output = fcntl(STDOUT_FILENO, F_DUPFD_CLOEXEC, 0)
    _ = fcntl(output, F_SETNOSIGPIPE, 1)  // a far side that went away cannot end the program
    _ = dup2(STDERR_FILENO, STDOUT_FILENO)
    _ = setvbuf(stdout, nil, _IOLBF, 0)  // what was printed before leaves now, on standard error
    let pipes = Pipes(
      input: input, output: output, otherEndOpen: true,
      receive: { [weak self] frame in
        guard let self else { return }
        if let attached { attached.receive(frame) } else { hosted?.arrived(self, frame) }
      },
      ended: { [weak self] _ in self?.end() })
    self.pipes = pipes
    Thread { pipes.readFrames() }.start()
  }

  /// Standard input ended: whoever started this program let it go.
  private func end() {
    over = true
    for tell in [attached?.ended, hosted?.ended] { tell?(inputEnded) }
    waiting.forEach { $0.resume() }
    waiting = []
  }
}

private let inputEnded = "the standard input ended"
#endif
