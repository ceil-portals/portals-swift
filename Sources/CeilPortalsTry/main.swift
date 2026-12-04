// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

// A run by hand, not a test: `CeilPortalsTry --run <name> <program> [argument ...]` starts a program that speaks on
// its standard input and output, enters a name it exposes, asks it things and prints one line for each. An env has
// its properties read, written and called by path; anything else has each action called that it says it has, with
// no payload. `CeilPortalsTry <base> [name]` does the same over two named pipes, with a program that was started
// first and reads <base>.in and writes <base>.out. The name is the last part of <base> when it is not given.
// `--help` or `-h` prints the usage.
import CeilPortals
import Foundation

let words = CommandLine.arguments
let runs = words.count > 1 && words[1] == "--run", helps = words.count > 1 && ["--help", "-h"].contains(words[1])
guard !helps && words.count > (runs ? 3 : 1) else {
  print("usage: CeilPortalsTry <base> [name]\n       CeilPortalsTry --run <name> <program> [argument ...]")
  exit(helps ? 0 : 1)
}
let base = words[1]
let name = runs ? words[2] : words.count > 2 ? words[2] : URL(fileURLWithPath: words[1]).lastPathComponent

/// A value as one line of JSON.
func json(_ value: Any?) -> String {
  guard let value else { return "nothing" }
  let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes])
  return data.map { String(decoding: $0, as: UTF8.self) } ?? "\(value)"
}

/// Reads, writes and calls the properties of an env. True when every answer
/// was the one expected.
@MainActor func tryEnv(_ env: HostSide) async -> Bool {
  var fine = true
  /// Prints `said` and what came back, or the error. `failing`: the code it should fail with.
  func ask(_ said: String, _ action: String, _ payload: Any?, failing: String? = nil) async -> Any? {
    do {
      let value = try await env.call(action, payload)
      print("\(said): \(json(value))")
      fine = fine && failing == nil
      return value
    } catch {
      print("\(said): \(error)")
      fine = fine && failing != nil && (error as? PortalError)?.code == failing
      return nil
    }
  }
  let schema = await ask("schema", "schema", nil)
  _ = await ask("get []", "get", [String]())
  // Every property down to the nested ones, in the schema's order.
  var nodes: [(path: [String], type: String, writable: Bool)] = []
  func walk(_ node: Any?, _ path: [String]) {
    for child in (node as? [String: Any])?["children"] as? [[String: Any]] ?? [] {
      let at = path + [child["key"] as? String ?? ""]
      let writable = (child["meta"] as? [String: Any])?["writable"] as? Bool == true
      nodes.append((at, child["type"] as? String ?? "", writable))
      walk(child, at)
    }
  }
  walk(schema, [])
  var has: [[String]: Any] = [:]
  for node in nodes where node.type != "function" {
    has[node.path] = await ask("get \(json(node.path))", "get", node.path)
  }
  let values = nodes.filter { ["number", "string", "boolean"].contains($0.type) }
  if let path = values.first(where: { $0.writable && $0.type == "number" })?.path {
    let raised = ((has[path] as? NSNumber)?.doubleValue ?? 0) + 1
    _ = await ask("set \(json(path)) \(json(raised))", "set", [path, raised] as [Any])
    let now = await ask("get \(json(path))", "get", path)
    fine = fine && (now as? NSNumber)?.doubleValue == raised
  }
  if let path = values.first(where: { !$0.writable })?.path {
    _ = await ask("set \(json(path)) \(json(has[path]))", "set", [path, has[path] ?? NSNull()] as [Any], failing: "denied")
  }
  _ = await ask("get [\"nothing\"]", "get", ["nothing"], failing: "unknown")
  if let path = nodes.first(where: { $0.type == "object" })?.path {
    _ = await ask("set \(json(path)) 1", "set", [path, 1] as [Any], failing: "denied")
  }
  if let path = nodes.first(where: { $0.type == "function" })?.path {
    _ = await ask("call \(json(path)) 1", "call", [path, 1] as [Any])
    _ = await ask("get \(json(path))", "get", path, failing: "denied")
  }
  if let path = values.first?.path {
    _ = await ask("call \(json(path))", "call", [path], failing: "denied")
  }
  return fine
}

/// Ends this program. A program it started that does not end with its input is ended half a second after its ether
/// is let go, so this one stays that long first: it leaves nothing running behind it.
@MainActor func end(_ code: Int32) async -> Never {
  if runs { try? await Task.sleep(for: .milliseconds(700)) }
  exit(code)
}

let portalsCore = PortalsCore()
do {
  let ether: any PortalsEther =
    runs
    ? ProgramEther(command: words[3], arguments: Array(words.dropFirst(4)))
    : PipeEther(toProgram: base + ".in", fromProgram: base + ".out")
  let host = try await portalsCore.enter(
    name, over: ether, actions: ["name": { _ in "try" }],
    onClose: { error in
      print(error)
      Task { await end(1) }
    })
  let described = try await host.call("@describe")
  print("@describe: \(json(described))")
  var fine = true
  if (described as? [String: Any])?["type"] as? String == "env" {
    fine = await tryEnv(host)
  } else {
    // Each action the host says it has, by name: a host in Swift names none.
    let actions = (described as? [String: Any])?["actions"] as? [String: Any] ?? [:]
    for action in actions.keys.sorted() {
      do {
        print("\(action): \(json(try await host.call(action)))")
      } catch let error as PortalError {
        print("\(action): \(error)")
      }
    }
  }
  host.close()
  await end(fine ? 0 : 1)
} catch {
  print(error)
  await end(1)
}
