# Portals in Swift

Portals lets one compute environment reach another: a browser page, a server, a phone app, a microcontroller. One side exposes actions under a name, and the other enters that name and calls them. The calls travel over a pipe, a USB cable, Bluetooth or any other medium, and each call ends with a value or an error. This package is portals in Swift, for the Mac, the iPhone and the iPad. It contains the portals core, written in C and run from Swift, and the ethers, which carry the core's messages, called frames, over each medium. The core complies with CEIL Portals, version 1.

## The products

| Product | Contents |
| --- | --- |
| `CeilPortals` | The core, `PortalsCore`; the values a call carries; `EnvRemote`, for reading, writing, calling and observing an env by path; an in-memory medium; the ethers that need only Foundation: over two named pipes, to a program this side starts, to the program that started this one, over a USB serial port, and to a portal over HTTP; and `JsonPackager`, which converts frames to and from JSON text for a custom ether |
| `CeilPortalsBle` | The Bluetooth LE ether. It is a separate product, so that an app that does not use Bluetooth does not link CoreBluetooth |

Add the package to your `Package.swift`, and the products you use to your target:

```swift
dependencies: [
  .package(url: "https://github.com/ceil-portals/portals-swift", from: "0.1.4")
],
targets: [
  .target(name: "MyApp", dependencies: [.product(name: "CeilPortals", package: "portals-swift")])
]
```

Then `import CeilPortals` in each file that uses it. The portals core in C comes with the package: the C library's repository is a git submodule of this one, in `portals-c`, and the Swift Package Manager fetches it automatically. If you clone the repository yourself, use `git clone --recurse-submodules`, or run `git submodule update --init` afterwards. Without the submodule, the build fails with `invalid custom path 'portals-c/core' for target 'CPortalsCore'`.

## Enter a name and call an action

The smallest example program of [the portals libraries in C](https://github.com/ceil-portals/portals-c) exposes an action, `hello`, under the name `greeter`, and talks over its standard input and output. On a Mac, this code starts that program, enters `greeter` and calls `hello`:

```swift
import CeilPortals

let core = PortalsCore()
let greeter = try await core.enter("greeter", over: ProgramEther(command: "/path/to/greeter"))
print(try await greeter.call("hello") ?? "nothing")  // hello
greeter.close()
```

`enter` waits until the host, the side that exposes the name, accepts this side as a visitor. It then returns a `HostSide`, the host's side of the connection as the visitor sees it: `call` calls one of the host's actions and waits for its result, and `close()` leaves the connection.

## Expose actions

```swift
import CeilPortals

let medium = LocalMedium()
let home = PortalsCore()
try home.expose("greeter", over: medium, allow: .everyone, actions: [
  "hello": { _, visitor in "hello, \(visitor.who)" }
])

let away = PortalsCore()
let greeter = try await away.enter("greeter", over: medium.ether(who: "alice"))
print(try await greeter.call("hello") ?? "nothing")  // hello, alice
```

Here both sides are in one program, connected by an in-memory medium. `expose` takes the name, the medium, who may enter, and the actions. An action is called with the payload of the call and the `Visitor` that made it, and its return value is the result of the call.

## Access control

Nobody can enter unless you allow it. `allow` is called for every call into the name, starting with the call that enters (`@enter`), with the caller's `who` and the name of the action called. When it returns false, the call fails with `denied`. A name exposed without `allow` rejects every visitor with `denied`. `.everyone` accepts everyone; use it when that is what you intend. A custom rule looks like this:

```swift
allow: Allow { who, action in who == "alice" || action == "@enter" || action == "hello" }
```

Here `alice` may call every action, and anyone else may enter and call `hello`. Entering is a call too, `@enter`: a caller whose `@enter` the rule rejects is not accepted, whatever else the rule would allow it to call. `allow` is also called for `@describe`, like any other action. `who` is the sender's identity, as reported by the ether: a `String`, empty if the ether identifies nobody, as on a pipe.

## Names

The name that actions are exposed under is an id in the frames: 1 to 36 visible ASCII characters, from `!` to `~`. The core accepts no other names: for any other name, `expose` and `enter` throw `failed` with the message `"<name>" is not a valid id: an id must be 1 to 36 visible ASCII characters (! to ~)`.

One core can expose up to 4 names and hold up to 16 connections at the same time, counting entered and hosted connections together. When a limit is reached, `expose` throws `failed` with `limit reached: a core can expose at most 4 names`, and `enter` throws `failed` with `limit reached: a core can hold at most 16 connections`. If a name is already exposed, `expose` throws `failed` with `"<name>" is already exposed`.

## Calls, values and errors

Everything runs on the main actor. Payloads and results are JSON values as Foundation represents them: `NSNull`, true and false, numbers, strings, arrays, and dictionaries with string keys. `nil` means no payload, or no value. A failure is thrown as a `PortalError`: its `code`, a `String`, is `denied`, `unknown`, `failed`, `gone` or `timeout`, and its `message` is the message that came with the error, or empty. If an action throws a `PortalError` with one of these codes, its call ends with that code and message; any other code, and any other error, ends the call with `failed`. A call to an action that does not exist fails with `unknown`.

An action exposed under a name is an `Action`: `(Any?, Visitor) async throws -> Any?`, on the main actor. An action that a visitor provides is a `VisitorAction`: `(Any?) async throws -> Any?`. `expose` takes its actions as `Actions`, and `enter` as `VisitorActions`. You can write either one inline as a dictionary literal, as above, or keep it in a variable and set its actions by name:

```swift
var actions: Actions = [:]
actions["hello"] = { _, visitor in "hello, \(visitor.who)" }
try home.expose("greeter", over: medium, allow: .everyone, actions: actions)
```

Setting a name to `nil` removes its action.

A call waits for its reply for as long as its connection is open. The core resends the call until the other side acknowledges it, through lost frames and through a medium that drops out and comes back, and the other side runs it once. A call that is still waiting when its connection ends throws `gone`. `call(_:_:timeout:)` takes an optional timeout, local to the caller: when it expires, the call throws `timeout`, but the call is not cancelled. It may still arrive and run, and its reply is then dropped. `enter` waits 10 seconds unless you pass another `timeout`; when it gives up, it leaves, so that the other side does not keep the connection.

## The two sides

`enter(_:over:actions:timeout:onClose:)` enters a name over the ether passed as `over:`. Its `actions` are for the host to call back, and each is called with the payload of the call. `onClose` is called with a `PortalError` when the connection ends for any reason other than the visitor calling `close()`. The `over` property of a `HostSide` is not an ether: it holds the reason the connection ended, and is nil while the connection is open.

`expose(_:over:description:type:allow:actions:onOpen:onClose:)` exposes a name over the medium passed as `over:`, and creates a `Visitor` for each program that enters, once its connection opens:

- `visitor.name` is the name the visitor entered.
- `visitor.who` is the visitor's identity, as reported by the ether.
- `visitor.call` calls an action that the visitor provided. A call to a visitor whose connection has ended fails immediately.
- `visitor.close()` ends the visit.

`onOpen` is called when a visitor's connection opens. `onClose` is called with the `Visitor` and a `PortalError` when a visitor's connection ends for any reason other than this side calling `close()` or `unexpose`. `unexpose(_:)` removes the name and ends the connection of each visitor, and of any peer that was accepted but has not opened its connection yet: each of them receives the ended frame. A visitor that goes away without leaving is not noticed: its visit stays open until the core needs its slot for another visitor.

The core replies to `@describe` itself, with `{ "id": "greeter", "description": "...", "actions": {} }`, where the description is the one passed to `expose`, or an empty one. It lists no actions. If `expose` was given a `type`, such as `env`, the reply includes the type too.

A core attaches an ether at the first `enter` over it, and detaches it when the core no longer uses it. `core.detach(ether)` drops an ether immediately: every connection on it ends with `gone`.

A name is exposed over a medium that serves many peers, each with its own ether:

- The core attaches a peer's ether when a frame from that peer arrives, and keeps it attached from the frame that accepts the peer until its visit ends.
- If a peer is accepted but then sends nothing more, the core detaches its ether after 8 seconds.
- A program on any other ether that the core has attached can also enter a name that the core exposes.

While an ether is attached or a name is exposed, the core resends, once a second, the entries that the other side of each connection has not acknowledged.

A core stays alive while a variable holds it, or while one of its connections is open. A core that nothing holds is deallocated immediately, and so is everything it exposed: `try PortalsCore().expose(...)` leaves nothing exposed.

## The ethers

| Ether | Connects to | Product |
| --- | --- | --- |
| `PipeEther(toProgram:fromProgram:)` | A program on this computer, over two named pipes | `CeilPortals` |
| `ProgramEther(command:arguments:environment:)` | A program this side starts, such as `ssh`, over its standard input and output. Mac only | `CeilPortals` |
| `StdioEther()` | The program that started this one, over this program's own standard input and output. It is both an ether and a medium to expose over. Mac only | `CeilPortals` |
| `UsbEther(port:)` | A device on a USB serial port | `CeilPortals` |
| `HttpEther(url:token:session:)` | A portal over HTTP. This side is always the visitor | `CeilPortals` |
| `LocalMedium` | Cores in one program: a medium to expose over, and `ether(who:)`, which returns an ether of the medium for each core that enters | `CeilPortals` |
| `BleEther(name:)` | A device over Bluetooth LE | `CeilPortalsBle` |

### The pipe

Each frame is prefixed with its length as a 2-byte big-endian integer. Start the program first, reading `<base>.in` and writing `<base>.out`, for example `program < sensor.in > sensor.out`: its shell waits until `PipeEther` opens both pipes, which it does when the core attaches it. If nothing reads `<base>.in` yet, `enter` throws `gone`. When the program ends, every connection on the ether ends with `gone` and the reason, which is passed to its `onClose`.

On macOS, `poll()` never reports that the writer of a named pipe has closed it. A program that waits in `poll()` before it reads would not notice the visitor leave: give it its input through `cat` instead, as in `cat sensor.in | program > sensor.out`.

### A program this side starts

```swift
let ether = ProgramEther(command: "/usr/bin/ssh", arguments: ["-T", "you@host", "--", "/path/to/greeter"])
let greeter = try await core.enter("greeter", over: ether, timeout: .seconds(20))
```

Here the program is `ssh`, which runs `greeter` on another computer and forwards its standard input and output.

- `command` is the program's path, such as `/usr/bin/ssh`, or a name without a `/`, such as `ssh`, which is looked up in the `PATH` that the program gets: the one in `environment` if it sets one, otherwise your app's own.
- On a Mac, `ProgramEther` starts the program when the core attaches the ether, and talks to it over the program's standard input and output, using the same framing as `PipeEther`: each frame is prefixed with its length as a 2-byte big-endian integer. The program must not write anything else to its standard output.
- When the core detaches the ether, the program's standard input is closed, and a program that does not exit then is terminated half a second later.
- Each line the program writes to its standard error is written to your app's standard error as it arrives.
- When the program exits on its own, every connection on the ether ends with `gone` and the last non-blank line the program wrote to its standard error, or `the other end closed` if it wrote none.
- If the program cannot be started, `enter` throws `failed`. For a name that is not in `PATH`, the message is `<command> could not be started: it is not in PATH`.
- If you pass `environment`, the program starts with your app's own environment plus the variables you pass, which take precedence. Without it, the program inherits your app's environment unchanged.

### The program that started this one

```swift
import CeilPortals

let core = PortalsCore()
let parent = StdioEther()
try core.expose("greeter", over: parent, allow: .everyone, actions: ["hello": { _, _ in "hello" }])
await parent.ended()
```

This is a complete program. Another program starts it and talks to it over its standard input and output, as `ProgramEther` and the stream ether of the portals libraries in C and Rust do. `StdioEther` carries frames over this program's own standard input and output, using the same framing as `PipeEther`. It is a medium, so that the program that started this one can enter what this one exposes, and an ether, so that this program can enter what that one exposes. Create only one `StdioEther` per program.

- From the first `expose` or `enter` over it, or from the first call to `ended()` if that comes earlier, standard output carries frames and nothing else. Anything your code writes there, for example with `print`, goes to standard error instead, one line at a time.
- When a visit ends, both streams stay open, and another visit can begin.
- `ended()` returns once standard input has ended, that is, once whoever started the program has closed it. If standard input has already ended, `ended()` returns immediately.
- When standard input ends, every connection on the ether ends with `gone` and `the standard input ended`, and the core unexposes the names exposed over it.

### USB serial

```swift
let sensor = try await core.enter("sensor", over: UsbEther(port: "usbmodem"))
```

`port` is a path such as `/dev/cu.usbmodem1101`, or the beginning of a port's name in `/dev` after `cu.`: the first port that matches is opened, in raw mode, when the core attaches the ether. If none matches, `enter` throws `failed` with `no USB port named <port> was found: is the device plugged in?`. It uses the same framing as `PipeEther`, and the port must carry nothing else. When the device is disconnected, every connection on the ether ends with `gone`, which is passed to its `onClose`.

### HTTP

```swift
let ether = HttpEther(
  url: URL(string: "https://example.com/portal")!, token: { ProcessInfo.processInfo.environment["PORTALS_TOKEN"] })
let thermostat = try await core.enter("thermostat", over: ether)
print(try await thermostat.call("get", ["target"]) ?? "nothing")
thermostat.close()
```

`HttpEther` connects to a portal over HTTP, as defined by [the "Over HTTP" section of the paradigm](https://github.com/ceil-portals/portals-paradigm#over-http). Such a portal is, for example, a server built with the portals library for TypeScript. The portal is always the host: you enter the names that it exposes, and the portal can call your actions only in its responses.

- Each frame is sent as the body of one `POST` request to the portal's address, as JSON text, with `Content-Type: application/json`. The body of a `2xx` response is one frame, or empty. At most 1,048,576 bytes of it are read: a longer body is discarded, and the response is then handled like a response with an empty body. The body of any other response is not read.
- `token` is called before every request, and the value that it returns is sent as `Authorization: Bearer <token>`. If it returns nil, or if you pass no `token`, the request has no `Authorization` header.
- The token is sent only to the portal's address: redirects are never followed, and a request that gets a redirect response fails.
- `401`, `403` or `404` means that the portal rejects this client. The ether sends no further requests, and every connection on it ends with `gone` and a message that includes the status, such as `the portal rejects this client: HTTP 401`. That error is passed to the connection's `onClose`, or thrown by an `enter` that is still waiting.
- A request also fails if its response has any other status that is not `2xx`, or if no response arrives. The connection's newest frame is then sent again 1 second later, and a frame that the core sends in the meantime waits until then.
- A frame from the portal arrives only in a response, so the ether polls. Each connection, identified by the `from` and `to` of its frames, has at most one request in flight. 1 second after a connection's last response, if no frame is waiting, its newest frame is sent again. The request timeout is 90 seconds, which allows a portal to hold a request open for up to 60 seconds until it has something to send (long polling).
- A frame that carries entries (calls or replies) is sent immediately: it replaces the connection's in-flight request, which is cancelled. No entry is lost, because the newest frame carries every entry that is not acknowledged yet, and the portal resends the entries that this side has not acknowledged. A frame that only acknowledges entries waits for the response to the in-flight request, and is replaced by a newer frame if the core sends one while it waits. A frame that is identical to the in-flight one is not sent again.
- The ended frame is sent immediately, and is resent only while its request fails. A connection is polled until its ended frame has been sent, or until a response carries the ended frame.
- When the core detaches the ether, the frames that were already passed to it are still sent, and every other request is cancelled.

`session` is the `URLSession` that sends the requests. The default is `URLSession.shared`.

### Bluetooth LE

```swift
import CeilPortalsBle

let lamp = try await core.enter("lamp", over: BleEther(name: "Lamp"), timeout: .seconds(20))
```

`name` is the name the device advertises, or the beginning of it. When the core attaches the ether, the ether looks for the device: while Bluetooth is on, it scans, picks the first device whose advertised name begins with `name`, connects, and subscribes to the device's portals service. Give `enter` enough time for this. A frame sent before the device is ready is dropped, and the core resends it within a second.

The device has one primary service, `7cbf0001-c9bd-463f-8789-e53d718f0ac1`, with two characteristics: `7cbf0002-c9bd-463f-8789-e53d718f0ac1`, which the ether writes to without response, and `7cbf0003-c9bd-463f-8789-e53d718f0ac1`, which notifies. A frame travels as packets. Each packet is one write or one notification, no longer than the connection carries at a time, and consists of a first byte followed by bytes of the frame. In the first byte, bit `0x80` marks the packet that ends the frame, and the low seven bits are the packet's position in the frame, counting from 0. A frame is split into at most 128 packets, so on a connection that carries 20 bytes at a time, the largest frame is 2,432 bytes. A frame that arrives can be up to 65,536 bytes. `BlePackets.cut` and `BleJoined` implement these rules, with no Bluetooth code.

When the medium ends, every connection on the ether ends with `gone` and one of these reasons, which is passed to its `onClose`, or thrown by an `enter` that is still waiting:

- `Bluetooth is off`
- `this app is not allowed to use Bluetooth`
- `Bluetooth is not supported on this device`
- `no Bluetooth device named "<name>" was found`, after 15 seconds of scanning
- `could not connect to "<name>"`
- `"<name>" has no portals service`
- `the Bluetooth connection ended`

When the core detaches the ether, packets waiting to be written are still sent, and the connection is cancelled 200 ms later. An app that uses `BleEther` must have `NSBluetoothAlwaysUsageDescription` in its `Info.plist`.

### A medium in memory

`LocalMedium` connects cores in one program, for trying portals out and for tests: one core exposes over the medium, and each of the others enters over its own ether from `medium.ether(who:)`. The core that exposes over the medium gets the `who` passed to `ether(who:)` as the sender's identity. A frame arrives one main-queue turn later, on the main actor.

### A custom ether or medium

An ether conforms to `PortalsEther`:

- `attach` starts its medium. It is given `receive`, which receives the frames that arrive, and `ended`, to call when the medium ends on its own.
- `send` sends one frame.
- `detach` releases the medium once the frames sent before it have left.
- `who` is the sender's identity, as reported by the ether, or empty if the ether identifies nobody.

Passing an empty frame to `receive`, as if it had arrived, makes every connection on the ether send its state, even a connection with no unacknowledged entries. A medium that may have lost frames passes one when it is back.

A medium that serves many peers, and that names are exposed over, conforms to `PortalsMedium`:

- `host` is given `arrived`, which receives each frame that a peer sends while the peer's ether is not attached, together with that ether, and `ended`, to call when the medium ends on its own. When `ended` is called, the core unexposes every name exposed over the medium.
- `unhost` stops hosting.

```swift
@MainActor public protocol PortalsEther: AnyObject {
  var who: String { get }  // empty if the ether does not implement it
  func attach(
    receive: @escaping @MainActor @Sendable ([UInt8]) -> Void, ended: @escaping @MainActor @Sendable (String) -> Void
  ) throws
  func send(_ frame: [UInt8])
  func detach()
}

@MainActor public protocol PortalsMedium: AnyObject {
  func host(
    arrived: @escaping @MainActor @Sendable (any PortalsEther, [UInt8]) -> Void,
    ended: @escaping @MainActor @Sendable (String) -> Void
  ) throws
  func unhost()
}
```

### Frames as JSON text

The core reads and writes every frame as bytes, in the paradigm's CBOR form. A custom ether whose medium carries text, such as a WebSocket, can carry the paradigm's JSON text instead. `JsonPackager` converts between the two forms, and `HttpEther` uses it as well:

- `JsonPackager.pack(frame)` packs a frame that was passed to `send` into JSON text, and returns a `String`. It returns nil if the frame has no JSON form. Do not send such a frame.
- `JsonPackager.unpack(text)` unpacks received text into the frame to pass to `receive`. It returns nil if the text is not a frame. Drop such text.

```swift
func send(_ frame: [UInt8]) {
  guard let text = JsonPackager.pack(frame) else { return }
  socket.send(.string(text)) { _ in }
}

// For each text message that arrives:
if let frame = JsonPackager.unpack(text) { receive(frame) }
```

A reply whose payload has no JSON form, such as a map whose keys are not strings, is packed as the error `failed`, with the message `the value has no JSON form`. Text that is a frame with a part that cannot be read, such as a `sync` that is not a number, still unpacks, so that the core applies the paradigm's rules to that part. Both functions are safe to call from any thread.

## An env

An env is the standard type that a name can be exposed with: it has a schema, and it is read with `get`, written with `set` and called with `call`, each by path, a list of names. Its reply to `@describe` includes `type: "env"`. The schema's shape and the rules of the four actions are in [the env README of the C library](https://github.com/ceil-portals/portals-c/blob/main/env/README.md).

`openEnv` enters an env and returns two things: an `EnvRemote`, which calls the env's actions for you, by path, and the `HostSide` of the connection:

```swift
let (thermostat, host) = try await core.openEnv("thermostat", over: ether)
print(try await thermostat.get() ?? "nothing")                    // every value
print(try await thermostat.get(["limits", "high"]) ?? "nothing")  // the value at ["limits", "high"]
try await thermostat.set(["target"], 22)
print(try await thermostat.call(["nudge"], 2) ?? "nothing")       // the result of nudge
print(try await thermostat.schema(["target"]) ?? "nothing")       // the node of target in the schema
host.close()
```

A path such as `["limits", "high"]` leads from the env down, one name per step, and the empty path `[]` is the env itself. `schema`, `get`, `set` and `call` each send the action of the same name, with the payload that the env type defines, and throw the env's errors unchanged:

- `schema(path)` sends `schema` with no payload, and returns the node at the path, found by `key` among the `children` of each node. If no node is at the path, it throws `unknown`. The path is optional and defaults to `[]`: `schema()` returns the whole schema.
- `get(path)` sends `get` with the path, and returns the value there. The path is optional and defaults to `[]`: `get()` returns every value.
- `set(path, value)` sends `set` with `[path, value]`. A nil value is sent as null.
- `call(path, payload)` sends `call` with `[path, payload]`, and returns the function's result. The payload is optional: if you pass none, it sends `[path]`. To send null as the payload, pass `NSNull()`.

`observe(_:_:)` calls your function with the value at a path, as `get` returns it, after each change at the path, above it or under it. With `["limits"]`, your function is called after a change at `["limits", "high"]`, at `["limits"]` or at `[]`, and not after one at `["celsius"]`. `observe` returns once the env has accepted the observation, with the function that stops it:

```swift
let stop = try await thermostat.observe(["limits"]) { limits in
  print(limits ?? "nothing")  // the value at ["limits"], after each change
}
// ...
await stop()
```

- The env must have the action `observe`. With an env that does not have it, `observe` throws `unknown`.
- The env notifies a visitor of a change by calling the visitor's action `changed` with the path that changed. `openEnv` provides that action. On a remote created without `hear` (see below), `observe` throws `unknown` with `this remote is not notified of changes: enter the env with openEnv`, and sends nothing.
- Your function is not called at the start. After you call `stop()`, it is not called again. `stop()` never throws.
- Functions that observe one path share one observation: the remote sends `observe` with `[path]` for the first, and with `[path, true]` when the last one stops. That call of `stop()` returns once the env has replied.
- Notifications that arrive while the value is being read result in one more read, after it. A read that fails calls no function.

`openEnv(_:over:actions:timeout:onClose:)` takes the same arguments as `enter`, and adds the action `changed` to your `actions`. If your `actions` include `changed`, it throws `failed` with `actions must not include "changed": openEnv provides it`, and enters nothing. If you pass no `timeout`, the default of `enter`, 10 seconds, applies. `close()` on the `HostSide` that it returns leaves the connection.

For a connection that you entered with `enter`, create the remote with `EnvRemote(_:hear:)`. Its first argument sends one action of the env with its payload and returns the result, as `HostSide.call` does. To observe over such a connection, provide the action `changed` yourself, and pass `hear`: it is called once, when the remote is created, with the function that receives each notification, and your action `changed` passes its payload to that function:

```swift
var notify: (@MainActor (Any?) -> Void)?
let host = try await core.enter("thermostat", over: ether, actions: [
  "changed": { path in
    notify?(path)
    return nil
  }
])
let thermostat = EnvRemote({ action, payload in try await host.call(action, payload) }, hear: { notify = $0 })
```

`hear` is optional: a remote created without it can do everything except observe.

To expose an env, expose its actions with `type: "env"`, as in `try home.expose("thermostat", over: medium, type: "env", allow: .everyone, actions: actions)`, where `actions` holds `schema`, `get`, `set` and `call`, and `observe` if the env can be observed. An env with `observe` calls `visitor.call("changed", path)` after each change, for every visitor that observes the path that changed, a path above it or a path under it. The rules of `observe` are in [the env README of the TypeScript library](https://github.com/ceil-portals/portals-ts/blob/main/env/README.md#change-notifications-observe).

## The limits

The package builds the core with these limits. They are fixed at build time: your code cannot change them.

| Limit | Value |
| --- | --- |
| Names one core exposes at the same time | 4 |
| Connections at the same time, entered and hosted together | 16 |
| The largest frame the core sends | 16,384 bytes |
| Unacknowledged calls and replies, per connection | 16,384 bytes |
| The longest visitor id the core holds | 36 bytes |
| A visitor not heard from in the last 8 seconds is quiet, and gives up its slot to a new visitor when all slots are taken | 8 seconds |

A payload or result must fit in one frame: a little under 16,384 bytes. A call that does not fit in its connection's queue of unacknowledged calls and replies throws `failed` with `the call could not be queued` immediately: it does not wait for space. A reply that does not fit there does wait: the core keeps it, and sends it once the other side has acknowledged the entries queued before it. A reply whose connection ends first is dropped.

## Platforms

macOS 14 and later, and iOS 17 and later, on the iPhone and the iPad. `ProgramEther` and `StdioEther` are available on the Mac only.

## The C files

`portals-c` is the C library's repository, a git submodule. The package builds the portals core from its `core/src` (`portals.h`, `portals.c` and `cbor.c`) and the JSON packager from its `packager-json/src` (`portals_json.h` and `portals_json.c`), all unchanged. `cbor.c` is the core's packager, the code that packs frames into bytes and unpacks them. It packs frames as CBOR, so the other side of a connection must pack them the same way, unless the ether carries frames as JSON text. `portals_json.c` is the JSON packager, which converts a frame between the core's bytes and the paradigm's JSON text, for `JsonPackager` and `HttpEther`. It uses no heap, and also needs `strtod` and `snprintf` from the C library. `Sources/CPortals` holds `shim.c`, which creates a core for Swift with this package's function table: frames are sent through the ether of their link, and `allow` is the rule the name was exposed with. Swift holds a pointer to the core and never reads its fields.

## Try it

`CeilPortalsTry` starts a program that talks over its standard input and output, enters a name the program exposes, and prints one line for each request it makes:

```sh
swift run CeilPortalsTry --run greeter /path/to/greeter
```

With the `greeter` from [the C library's README](https://github.com/ceil-portals/portals-c#readme), once built, it prints the result of `@describe`, then the result of each action that the host lists, called with no payload:

```
@describe: {"actions":{"hello":{}},"description":"says hello","id":"greeter"}
hello: "hello"
```

`swift run CeilPortalsTry <base> [name]` does the same over two named pipes, with a program that was started first and reads `<base>.in` and writes `<base>.out`. The name it enters is the last component of the path, or the argument given after it. The program given to `--run` is a path, or a name looked up in `PATH`. `--help` or `-h` prints the usage.

For an env, such as the `thermostat` from the C library's README, `CeilPortalsTry` prints one line for each of these requests, after `@describe`. A code in parentheses is the error that the request is expected to fail with.

1. The `schema`.
2. `get []`, which returns every value.
3. A `get` of each property in the schema, except the functions.
4. A `set` of the first writable number to one more than its value, then a `get` of it again.
5. A `set` of the first value that is not writable, to the value it has (`denied`).
6. A `get` of `["nothing"]` (`unknown`).
7. A `set` of 1 on the first property that contains properties (`denied`).
8. A `call` of the first function with 1, then a `get` of it (`denied`).
9. A `call` of the first value (`denied`).

It exits with 0 when every reply is the expected one, and with 1 otherwise.

`swift run CeilPortalsTry --http <url> <name>` enters a name that the portal at `<url>` exposes over HTTP. It prints the reply to `@describe`, and for an env also its `schema` and the result of `get` with an empty path, each as one line of JSON, and then closes the connection. It exits with 0, or with 1 if entering or a call fails. If the environment variable `PORTALS_TOKEN` is set, its value is sent as the token:

```sh
PORTALS_TOKEN=<token> swift run CeilPortalsTry --http https://example.com/portal thermostat
```

## Testing

```sh
swift run CeilPortalsChecks
swift test
```

`CeilPortalsChecks` tests:

- the packet rules of the Bluetooth ether, against the test cases of the C library in `portals-c/ether-ble/conformance/packets.json`;
- the core's Swift API, with two cores in one program over an in-memory medium;
- the ethers for programs: a program started by its name in `PATH`; another copy of this program, which this one starts, exposing over `StdioEther`, with its standard error forwarded; and one more copy that only waits for its standard input to end.

It prints one line for each check and a final line with the count, and exits with 1 if a check fails. `swift test` runs the tests of the Swift API. They include tests of `EnvRemote` and `openEnv` against an env that runs inside the test process, tests of `JsonPackager` against the paradigm's test cases, and tests of `HttpEther` against a portal that runs inside the test process, so no request leaves the process. The paradigm's test cases are read from `examples.txt` in [the paradigm's repository](https://github.com/ceil-portals/portals-paradigm). The tests look for that repository in the folder named by the environment variable `PARADIGM`, or else in a folder named `portals-paradigm` next to this repository. If the file cannot be read, the test fails with a message that includes the path it tried. The tests use XCTest, which comes with Xcode but not with the Command Line Tools alone. If `swift` uses the Command Line Tools, `swift test` fails with `unable to resolve module dependency: 'XCTest'`; this command runs the tests with Xcode's tools instead:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
```

## Licence

MIT, see [LICENSE](LICENSE). Every source file states this in its first two lines.

The licence does not grant the right to use the name CEIL Portals, a trademark of ceil.dev. [The paradigm's `TRADEMARK.md`](https://github.com/ceil-portals/portals-paradigm/blob/main/TRADEMARK.md) explains when a program may state that it complies with CEIL Portals.
