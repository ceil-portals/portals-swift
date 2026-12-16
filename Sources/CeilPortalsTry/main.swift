// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

// A manual run, not a test: `CeilPortalsTry --run <name> <program> [argument ...]` starts a program that talks over
// its standard input and output, enters a name it exposes, makes requests and prints one line for each. For an env,
// it reads, writes and calls the properties by path; for anything else, it calls each action that the host lists,
// with no payload. `CeilPortalsTry <base> [name]` does the same over two named pipes, with a program that was
// started first and reads <base>.in and writes <base>.out. If the name is not given, it is the last component of
// <base>. `CeilPortalsTry --http <url> <name>` enters a name at a portal's address over HTTP, prints the reply to
// `@describe` and, for an env, its schema and the result of `get` with an empty path, each as one line of JSON, and
// closes the connection. If the environment variable PORTALS_TOKEN is set, its value is sent as the token. `--help`
// or `-h` prints the usage.
import CeilPortals
import Foundation

let words = CommandLine.arguments
let runs = words.count > 1 && words[1] == "--run", helps = words.count > 1 && ["--help", "-h"].contains(words[1])
let http = words.count > 1 && words[1] == "--http"
guard !helps && words.count > (runs || http ? 3 : 1),
  !http || ["http", "https"].contains(URL(string: words[2])?.scheme ?? "")
else {
  print(
    "usage: CeilPortalsTry <base> [name]\n       CeilPortalsTry --run <name> <program> [argument ...]\n"
      + "       CeilPortalsTry --http <url> <name>")
  exit(helps ? 0 : 1)
}
let base = words[1]
let name = runs ? words[2] : http ? words[3] : words.count > 2 ? words[2] : URL(fileURLWithPath: words[1]).lastPathComponent

/// A value as one line of JSON.
func json(_ value: Any?) -> String {
  guard let value else { return "nothing" }
  let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes])
  return data.map { String(decoding: $0, as: UTF8.self) } ?? "\(value)"
}

/// Reads, writes and calls the properties of an env.
///
/// - Returns: True if every reply was the expected one.
@MainActor func tryEnv(_ env: HostSide) async -> Bool {
  var fine = true
  /// Prints `said` and the result, or the error.
  ///
  /// - Parameter failing: The code that the call is expected to fail with.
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
  // Every property, including nested ones, in the schema's order.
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

/// Exits this program. A program it started that does not exit when its input ends is terminated half a second
/// after its ether is detached, so this program waits that long first, to leave nothing running. Over HTTP, it waits
/// the same length of time for the request that carries the ended frame.
@MainActor func end(_ code: Int32) async -> Never {
  if runs || http { try? await Task.sleep(for: .milliseconds(700)) }
  exit(code)
}

let portalsCore = PortalsCore()
do {
  let token = ProcessInfo.processInfo.environment["PORTALS_TOKEN"]
  let ether: any PortalsEther =
    runs
    ? ProgramEther(command: words[3], arguments: Array(words.dropFirst(4)))
    : http
    ? HttpEther(url: URL(string: words[2])!, token: { token }) as any PortalsEther
    : PipeEther(toProgram: base + ".in", fromProgram: base + ".out")
  let host = try await portalsCore.enter(
    name, over: ether, actions: ["name": { _ in "try" }],
    onClose: { error in
      print(error)
      Task { await end(1) }
    })
  let described = try await host.call("@describe")
  if http {
    print(json(described))
    if (described as? [String: Any])?["type"] as? String == "env" {
      print(json(try await host.call("schema")))
      print(json(try await host.call("get", [String]())))
    }
    host.close()
    await end(0)
  }
  print("@describe: \(json(described))")
  var fine = true
  if (described as? [String: Any])?["type"] as? String == "env" {
    fine = await tryEnv(host)
  } else {
    // Each action that the host lists, by name. A host in Swift lists none.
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
