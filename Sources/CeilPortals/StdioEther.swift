// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

#if os(macOS)
import Foundation

/// An ether and a medium to the program that started the application, over the application's own standard input
/// and output. Frames are read from standard input and written to standard output, using the same framing and the same
/// limits as `PipeEther`: each frame is prefixed with its length as a 2-byte big-endian integer. The application
/// exposes names over it, for the program that started it to enter, and enters names over it. The application must
/// create only one: two would share its standard input.
///
/// From the first `attach`, `host` or `ended` on, standard output carries frames and nothing else: whatever the
/// application itself writes there, such as with `print`, goes to its standard error, one line at a time. A detach
/// keeps both streams open: a later frame goes to the core that hosts over the medium, if one does, and another
/// visit can begin. When standard input ends, every connection on it ends with `gone` and
/// `the standard input ended`, and the medium ends: the core unexposes the names exposed over it. The same happens,
/// with `the other end does not read`, when too many frames wait to be written. `who` is empty.
@MainActor public final class StdioEther: PortalsEther, PortalsMedium {
  private var pipes: Pipes?  // from the first attach, host or ended on
  private var attached: (receive: @MainActor ([UInt8]) -> Void, ended: @MainActor (String) -> Void)?
  private var hosted: (arrived: @MainActor (any PortalsEther, [UInt8]) -> Void, ended: @MainActor (String) -> Void)?
  private var endReason: String?  // the reason, once the ether has ended
  private var waiting: [CheckedContinuation<Void, Never>] = []

  public init() {}

  /// Returns once the application's standard input has ended, that is, once whoever started the application has
  /// closed it, or once the ether has ended because the other end does not read. If the application has exposed and
  /// entered nothing over the ether, it takes over standard input and output as the first `attach` or `host` does.
  public func ended() async {
    try? take()
    if endReason == nil { await withCheckedContinuation { waiting.append($0) } }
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

  /// Takes over standard input and output, the first time it is called. Frames are written through a separate copy
  /// of standard output, and standard output itself points to standard error from then on, line-buffered.
  private func take() throws {
    if let endReason { throw PortalError(code: "gone", message: endReason) }
    guard pipes == nil else { return }
    let input = fcntl(STDIN_FILENO, F_DUPFD_CLOEXEC, 0), output = fcntl(STDOUT_FILENO, F_DUPFD_CLOEXEC, 0)
    _ = fcntl(output, F_SETNOSIGPIPE, 1)  // a write cannot terminate the application if the reader has gone away
    _ = dup2(STDERR_FILENO, STDOUT_FILENO)
    _ = setvbuf(stdout, nil, _IOLBF, 0)  // what was printed before is written out now, to standard error
    let pipes = Pipes(
      input: input, output: output, otherEndOpen: true,
      receive: { [weak self] frame in
        guard let self else { return }
        if let attached { attached.receive(frame) } else { hosted?.arrived(self, frame) }
      },
      ended: { [weak self] reason in self?.end(reason == notReading ? reason : "the standard input ended") })
    self.pipes = pipes
    Thread { pipes.readFrames() }.start()
  }

  /// Called when the ether ends: whoever started the application has closed its standard input, or does not read its
  /// standard output.
  private func end(_ reason: String) {
    endReason = reason
    for tell in [attached?.ended, hosted?.ended] { tell?(reason) }
    waiting.forEach { $0.resume() }
    waiting = []
  }
}
#endif
