# Portals in Swift

Portals lets one compute environment reach another: a browser page, a server, a phone app, a microcontroller. One side exposes actions under a name, and the other enters that name and calls them. The calls travel over a pipe, a USB cable, Bluetooth or any other medium, and each call ends with a value or an error. This package is portals in Swift, for the Mac, the iPhone and the iPad. It contains the portals core, written in C and run from Swift, and the ethers, which carry the core's messages, called frames, over each medium. The core complies with CEIL Portals, version 1.

## The products

| Product | Contents |
| --- | --- |
| `CeilPortals` | The core, `PortalsCore`; the values a call carries; `SpaceRemote`, for reading, writing, calling and observing a space by path; an in-memory medium; the ethers that need only Foundation: over two named pipes, to a program this side starts, to the program that started this one, over a USB serial port, and to a portal over HTTP; and `JsonPackager`, which converts frames to and from JSON text for a custom ether |
| `CeilPortalsBle` | The Bluetooth LE ether. It is a separate product, so that an app that does not use Bluetooth does not link CoreBluetooth |
| `CeilPortalsE2EE` | `E2EESessions`, which encrypts frames end to end for an ether that sends them through a relay, and `KeyText`, which writes a public key as text and reads it. See [End-to-end encryption](#end-to-end-encryption) |

Add the package to your `Package.swift`, and the products you use to your target:

```swift
dependencies: [
  .package(url: "https://github.com/ceil-portals/portals-swift", exact: "0.2.0-beta.1")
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
let greeter = try await core.open("greeter", over: ProgramEther(command: "/path/to/greeter"))
print(try await greeter.call("hello") ?? "nothing")  // hello
greeter.close()
```

`open` waits until the host, the side that exposes the name, accepts this side as a visitor. It then returns a `HostSide`, the host's side of the connection as the visitor sees it: `call` calls one of the host's actions and waits for its result, and `close()` leaves the connection.

## Expose actions

```swift
import CeilPortals

let medium = LocalMedium()
let home = PortalsCore()
try home.expose("greeter", over: medium, allow: .everyone, actions: [
  "hello": { _, visitor in "hello, \(visitor.who)" }
])

let away = PortalsCore()
let greeter = try await away.open("greeter", over: medium.ether(who: "alice"))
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

The name that actions are exposed under is an id in the frames: 1 to 36 visible ASCII characters, from `!` to `~`. The core accepts no other names: for any other name, `expose` and `open` throw `failed` with the message `"<name>" is not a valid id: an id must be 1 to 36 visible ASCII characters (! to ~)`.

The name of an action must not be empty, must not start with `@`, because such names are reserved, and must not contain a null character. If one of the `actions` has such a name, `expose` and `open` throw `failed` with `"<name>" is not a valid action name: it must not be empty, start with @ or contain a null character`. A call with a name that is empty or contains a null character throws `failed` with `the name of an action must not be empty or contain a null character`, and nothing is sent.

One core can expose up to 4 names and hold up to 64 connections at the same time, counting entered and hosted connections together. When a limit is reached, `expose` throws `failed` with `limit reached: a core can expose at most 4 names`, and `open` throws `failed` with `limit reached: a core can hold at most 64 connections`. If a name is already exposed, `expose` throws `failed` with `"<name>" is already exposed`.

## Calls, values and errors

Everything runs on the main actor. Payloads and results are JSON values as Foundation represents them: `NSNull`, true and false, numbers, strings, arrays, and dictionaries with string keys. `nil` means no payload, or no value. A failure is thrown as a `PortalError`: its `code`, a `String`, is `denied`, `unknown`, `failed`, `gone` or `timeout`, and its `message` is the message that came with the error, or empty. If an action throws a `PortalError` with one of these codes, its call ends with that code and message; any other code, and any other error, ends the call with `failed`. A call to an action that does not exist fails with `unknown`.

An action exposed under a name is an `Action`: `(Any?, Visitor) async throws -> Any?`, on the main actor. An action that a visitor provides is a `VisitorAction`: `(Any?) async throws -> Any?`. `expose` takes its actions as `Actions`, and `open` as `VisitorActions`. You can write either one inline as a dictionary literal, as above, or keep it in a variable and set its actions by name:

```swift
var actions: Actions = [:]
actions["hello"] = { _, visitor in "hello, \(visitor.who)" }
try home.expose("greeter", over: medium, allow: .everyone, actions: actions)
```

Setting a name to `nil` removes its action.

A call waits for its reply for as long as its connection is open. The core resends the call until the other side acknowledges it, through lost frames and through a medium that drops out and comes back, and the other side runs it once. A call that is still waiting when its connection ends throws `gone`, with the message of the error that ended the connection. That error can have another code: `endReason` contains it. `call(_:_:timeout:)` takes an optional timeout, local to the caller: when it expires, the call throws `timeout`, but the call is not cancelled. It may still arrive and run, and its reply is then dropped. `open` waits 10 seconds unless you pass another `timeout`; when it gives up, it leaves, so that the other side does not keep the connection.

The core sends at the end of a run of the main actor: after your code has returned, and after the work that is already waiting for the main actor. Everything that was queued for a connection in that run is sent in one frame, such as calls that you start together, or the replies of actions that end together. Calls and replies that were queued before `close()`, `unexpose(_:)` or `core.detach(_:)` are still sent.

## The two sides

`open(_:over:description:type:actions:timeout:onClose:)` enters a name over the ether passed as `over:`. Its `actions` are for the host to call back, and each is called with the payload of the call. The host can call `@describe` on this side, and the reply includes `description` and `type`, as shown below. `onClose` is called with a `PortalError` when the connection ends for any reason other than the visitor calling `close()`. It is not called if `open` throws, and never before `open` returns: if the connection ends before that, `open` throws the error that ended it. The `endReason` property of a `HostSide` contains the error that ended the connection, and is nil while the connection is open.

`expose(_:over:description:type:allow:actions:onOpen:onClose:)` exposes a name over the medium passed as `over:`, and creates a `Visitor` for each program that enters, once its connection opens:

- `visitor.name` is the name the visitor entered.
- `visitor.who` is the visitor's identity, as reported by the ether.
- `visitor.call` calls an action that the visitor provided, or `@describe`. A call to a visitor whose connection has ended fails immediately.
- `visitor.close()` ends the visit.

`onOpen` is called when a visitor's connection opens. `onClose` is called with the `Visitor` and a `PortalError` when a visitor's connection ends for any reason other than this side calling `close()` or `unexpose`. `unexpose(_:)` removes the name and ends the connection of each visitor, and of any peer that was accepted but has not opened its connection yet: each of them receives the ended frame. A visitor that goes away without leaving is not noticed: its visit stays open until the core needs its slot for another visitor.

The core replies to `@describe` itself, with a reply such as `{ "id": "greeter", "description": "...", "actions": { "hello": {} } }`. The description is the one passed to `expose`, or an empty one, and `actions` has an empty object for each action. If `expose` was given a `type`, such as `space`, the reply includes the type, and `actions` is empty, because the type defines the actions.

The core of a visitor replies to `@describe` too, with what the visitor provides, and `visitor.call("@describe")` returns that reply, such as `{ "description": "alice's phone", "actions": { "ring": {} } }`. It has no `id`. The description is the one passed to `open`, or an empty one, and `actions` has an empty object for each action that the visitor provided. If `open` was given a `type`, the reply includes the type, and `actions` is empty, because the type defines the actions.

A core attaches an ether at the first `open` over it, and detaches it when the core no longer uses it. `core.detach(ether)` drops an ether immediately: every connection on it ends with `gone`.

A name is exposed over a medium that serves many peers, each with its own ether:

- The core attaches a peer's ether when a frame from that peer arrives, and keeps it attached from the frame that accepts the peer until its visit ends.
- If a peer is accepted but then sends nothing more, the core detaches its ether after 8 resend intervals, which is 8 seconds by default.
- A program on any other ether that the core has attached can also enter a name that the core exposes.

While an ether is attached or a name is exposed, the core resends the entries that the other side of each connection has not acknowledged, once per resend interval. The default is 1 second, and `PortalsCore(resendInterval: .seconds(5))` sets another one. The interval must be above zero, and longer than the round-trip time of every medium that the core uses: otherwise, the core resends entries whose acknowledgement is still in transit.

A core stays alive while a variable holds it, or while one of its connections is open. A core that nothing holds is deallocated immediately, and so is everything it exposed: `try PortalsCore().expose(...)` leaves nothing exposed.

## Frames of another version

The core uses version 1 of the frames, and both sides of a connection must use the same version. When a frame of another version arrives, the core reads its two ids, `from` and `to`, and nothing else in it:

- If the frame belongs to a connection, the connection ends with `failed`, and the other side receives the ended frame. An `open` that is still waiting throws `failed`. On an open connection, `onClose` is called with `failed`, and a call that is still waiting throws `gone`. A frame from [another sender](#a-custom-ether-or-medium) is dropped instead, and the connection stays open.
- If the frame belongs to no connection, and is addressed to a name that the core exposes, the other side receives the ended frame with `failed`. No connection begins, and neither `allow` nor `onOpen` is called.
- Any other frame of another version is dropped, and the core sends nothing in return.

So a visitor that uses another version cannot enter a name that you expose, and `open` throws `failed` if the host uses a later version. [The paradigm](https://github.com/ceil-portals/portals-paradigm#frames-of-another-version) defines how a frame states that it is of another version.

## End-to-end encryption

The product `CeilPortalsE2EE` is for an ether whose payloads pass through a relay, a server that forwards each payload to an address. It encrypts the frames between two sides, so that the relay cannot read, change or forge a frame. It encrypts with CryptoKit, and does not depend on `CeilPortals`.

This implementation has not had an independent security audit.

Each side has a key pair (Curve25519). The side that sends the first frame must know the public key of the other side, for example from a link. The first frame starts a handshake of two messages: the pattern IK of the [Noise Protocol Framework](https://noiseprotocol.org/noise.html). After the handshake, the two sides have a session: two keys, one for each direction, which encrypt the frames with AES-256-GCM.

In this example, both sides are in one process, and the dictionary `sides` acts as the relay:

```swift
import CeilPortalsE2EE
import CryptoKit

let aliceKey = Curve25519.KeyAgreement.PrivateKey(), bobKey = Curve25519.KeyAgreement.PrivateKey()
let sides = ["alice": E2EESessions(privateKey: aliceKey), "bob": E2EESessions(privateKey: bobKey)]
let toBob = RemoteSide(address: "bob", key: bobKey.publicKey)

for _ in 1 ... 2 {  // the first frame starts the handshake and is dropped, and the second one arrives
  var outputs = sides["alice"]!.send([1, 2, 3], to: toBob).map { (side: "alice", output: $0) }
  while !outputs.isEmpty {
    let (side, output) = outputs.removeFirst()
    switch output {
    case .payload(let payload, to: let address):  // a relay would forward it to this address
      outputs += sides[address]!.receive(payload, from: side).map { (side: address, output: $0) }
    case .frame(let frame, from: let remoteSide):
      print("\(side): the frame \(frame) from \(remoteSide.address)")
    case .state(for: let remoteSide):
      print("\(side): a session with \(remoteSide.address) has begun")
    }
  }
}
```

It prints:

```
alice: a session with bob has begun
bob: a session with alice has begun
bob: the frame [1, 2, 3] from alice
```

`E2EESessions(privateKey:)` creates the sessions of one side from its private key. Your ether calls two methods:

- `send(_:to:)` with each frame that the core sends, and the `RemoteSide` that the frame is for: an address and a public key.
- `receive(_:from:)` with each payload that arrives, and the address that it came from, as reported by the relay.

Both return an array of `E2EESessions.Output`. Your ether must handle the outputs in order:

| Output | What your ether must do |
| --- | --- |
| `.payload(payload, to: address)` | Send the payload to the address, as one message |
| `.frame(frame, from: remoteSide)` | Pass the frame to the core, as a frame that arrived from this remote side |
| `.state(for: remoteSide)` | Make the core resend what this remote side has not acknowledged: pass an empty frame to the `receive` function of the remote side's ether, as described in [A custom ether or medium](#a-custom-ether-or-medium). A session has begun, and frames that were sent before it may have been dropped |

`KeyText.write(key)` returns a public key as text, for example for a link: 43 characters, its 32 bytes in base64url without padding. `KeyText.read(text)` returns the key, or nil if the text is not a key. Every key has exactly one text, so `read` returns nil for any other form of it.

- The key identifies a remote side, and the address does not: the relay reports the address, and could report a wrong one. A remote side has proved that it holds the private key for the key in `remoteSide`. Use this key for access control, for example with `KeyText.write(remoteSide.key)` as the `who` of the remote side's ether.
- The side that starts a handshake already knows the key of the other side. The other side receives a key in the handshake, and anyone can create a key: decide what a remote side with an unknown key may do.
- Keep the private key secret: whoever has a copy of it can act as this side in new sessions, and read the frames that other sides send in them. In a recording of sessions that they were not part of, they can read the public keys of the sides that started a handshake with this side, but no frame. They also cannot act as another side towards this side.
- A frame is dropped while there is no session with its remote side. The core resends what the other side has not acknowledged.
- The relay can lose, delay, repeat and reorder payloads. A frame is passed to the core at most once, and possibly in another order. The core handles that.
- A frame can have at most 65,510 bytes. A larger one is dropped.
- Call `send` when your ether can send the payload. If frames must wait, keep the frames and not the payloads, so that a newer frame can still replace an older one.
- The methods are synchronous and use no lock. Use an object from one thread or one actor at a time.

`E2EESessions(privateKey:)` has two more parameters, both optional: `now` returns the wall-clock time in milliseconds, and `ephemeralKey` returns the new private key that each handshake needs. By default, they use the system's clock and a random key. Pass other functions only in tests.

The sessions have these limits. Your code can lower the last one, and cannot change the others.

| Limit | Value |
| --- | --- |
| Remote sides that are held at the same time. A new one beyond this number replaces the one used longest ago | 256 |
| Remote sides that are held at the same time for one address. A new one beyond this number replaces the one used longest ago at that address | 4 |
| Handshakes that are held at the same time after another side started them and before its first encrypted payload arrives, at most one per address. A new one beyond this number replaces the oldest | 64 |
| The time after which such a handshake is forgotten | 30 seconds |
| The time after which a handshake that this side started is forgotten if there is no response | 30 seconds |
| The minimum time between two payloads that start a handshake with one remote side | 1 second |
| The minimum time between two payloads that report to one address that there is no session | 1 second |
| Addresses that receive such a report within one second | 64 |
| The time without an encrypted payload from a remote side, while this side sends to it, after which the next frame starts a handshake. A frame that is sent after a pause of this length begins a new count | 5 seconds |
| The age of a session after which the next frame starts a handshake. The session is used until the handshake is complete | 1 hour |
| The age after which a session is forgotten | 2 hours |
| Encrypted payloads that this side sends in one session. The next frame is dropped and starts a handshake | 4,294,967,296 |

To lower the last limit, create the sessions with `E2EESessions(privateKey:maxDataMessages:)`, which has the same optional parameters. `maxDataMessages` is a number from 1 to 4,294,967,296, and the initializer returns nil for any other number. In a session that this side started, the first encrypted payload that it sends contains no frame, and counts too: with 1, this side sends no frame in that session.

`E2EESessions` does not use a timer. A session or a handshake that has expired is removed at the next call of `send` or `receive`, and its keys stay in memory until then. To remove it on time, call `receive([], from: "")` on a timer: an empty payload is dropped, and the call removes everything that has expired.

`CeilPortalsE2EE` does not do the following:

- It does not send or receive anything. Your ether sends the payloads, and passes the ones that arrive to `receive`.
- It does not store the private key. Your app stores the `rawRepresentation` of the key, for example in the Keychain, and creates the key from it with `Curve25519.KeyAgreement.PrivateKey(rawRepresentation:)`. A side with another private key is another remote side.
- It does not store the sessions. They are forgotten when the object is released, and the next frame starts a handshake.
- It does not hide from the relay which addresses exchange payloads, when they do, and how many bytes they send.

`swift test` includes the tests of this product. This command runs only them:

```sh
swift test --filter CeilPortalsE2EETests
```

The tests read their test cases from `vectors.json` and `sessions.json` in [the repository `e2ee-vectors`](https://github.com/ceil-portals/e2ee-vectors). They look for that repository in the folder named by the environment variable `E2EE_VECTORS`, or else in a folder named `e2ee-vectors` next to this repository. If a file cannot be read, the test fails with a message that includes the path it tried. One test compares the handshake with a published test vector for `Noise_IK_25519_AESGCM_SHA256`, from the test vectors of cacophony, an implementation of Noise. It reads the file `cacophony.txt` from the path in the environment variable `NOISE_VECTORS`, and is skipped if the variable is not set.

## The ethers

| Ether | Connects to | Product |
| --- | --- | --- |
| `PipeEther(toProgram:fromProgram:)` | A program on this computer, over two named pipes | `CeilPortals` |
| `ProgramEther(command:arguments:environment:)` | A program this side starts, such as `ssh`, over its standard input and output. Mac only | `CeilPortals` |
| `StdioEther()` | The program that started this one, over this program's own standard input and output. It is both an ether and a medium to expose over. Mac only | `CeilPortals` |
| `UsbEther(port:)` | A device on a USB serial port | `CeilPortals` |
| `HttpEther(url:format:token:session:pollInterval:retryDelay:requestTimeout:)` | A portal over HTTP, with frames as JSON text or as the core's bytes. This side is always the visitor | `CeilPortals` |
| `LocalMedium` | Cores in one program: a medium to expose over, and `ether(who:)`, which returns an ether of the medium for each core that enters | `CeilPortals` |
| `BleEther(name:)` | A device over Bluetooth LE | `CeilPortalsBle` |

### The pipe

Each frame is prefixed with its length as a 2-byte big-endian integer. Start the program first, reading `<base>.in` and writing `<base>.out`, for example `program < sensor.in > sensor.out`: its shell waits until `PipeEther` opens both pipes, which it does when the core attaches it. If nothing reads `<base>.in` yet, `open` throws `gone`. When the program ends, every connection on the ether ends with `gone` and the reason, which is passed to its `onClose`.

An empty frame that arrives is skipped, and the number of frames that wait is limited in each direction. The same applies to `ProgramEther`, `StdioEther` and `UsbEther`:

- At most 64 frames that have arrived wait for the main actor. While that many wait, the ether reads nothing more, so the other end has to wait.
- At most 4,096 frames wait to be written. If the core sends one more, the ether ends: every connection on it ends with `gone` and `the other end does not read`, and the frames that wait are not written.

On macOS, `poll()` never reports that the writer of a named pipe has closed it. A program that waits in `poll()` before it reads would not notice the visitor leave: give it its input through `cat` instead, as in `cat sensor.in | program > sensor.out`.

### A program this side starts

```swift
let ether = ProgramEther(command: "/usr/bin/ssh", arguments: ["-T", "you@host", "--", "/path/to/greeter"])
let greeter = try await core.open("greeter", over: ether, timeout: .seconds(20))
```

Here the program is `ssh`, which runs `greeter` on another computer and forwards its standard input and output.

- `command` is the program's path, such as `/usr/bin/ssh`, or a name without a `/`, such as `ssh`, which is looked up in the `PATH` that the program gets: the one in `environment` if it sets one, otherwise your app's own.
- On a Mac, `ProgramEther` starts the program when the core attaches the ether, and talks to it over the program's standard input and output, using the same framing as `PipeEther`: each frame is prefixed with its length as a 2-byte big-endian integer. The program must not write anything else to its standard output.
- When the core detaches the ether, the program's standard input is closed, and a program that does not exit then is terminated half a second later.
- Each line the program writes to its standard error is written to your app's standard error as it arrives.
- When the program exits on its own, every connection on the ether ends with `gone` and the last non-blank line the program wrote to its standard error, or `the other end closed` if it wrote none.
- If the program cannot be started, `open` throws `failed`. For a name that is not in `PATH`, the message is `<command> could not be started: it is not in PATH`.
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

- From the first `expose` or `open` over it, or from the first call to `ended()` if that comes earlier, standard output carries frames and nothing else. Anything your code writes there, for example with `print`, goes to standard error instead, one line at a time.
- When a visit ends, both streams stay open, and another visit can begin.
- `ended()` returns once standard input has ended, that is, once whoever started the program has closed it, or once the ether has ended because the other end does not read. If the ether has already ended, `ended()` returns immediately.
- When standard input ends, every connection on the ether ends with `gone` and `the standard input ended`, and the core unexposes the names exposed over it. The same happens, with `the other end does not read`, if [too many frames wait to be written](#the-pipe).

### USB serial

```swift
let sensor = try await core.open("sensor", over: UsbEther(port: "usbmodem"))
```

`port` is a path such as `/dev/cu.usbmodem1101`, or the beginning of a port's name in `/dev` after `cu.`: the first port that matches is opened, in raw mode, when the core attaches the ether. If none matches, `open` throws `failed` with `no USB port named <port> was found: is the device plugged in?`. It uses the same framing as `PipeEther`, and the port must carry nothing else. When the device is disconnected, every connection on the ether ends with `gone`, which is passed to its `onClose`.

### HTTP

```swift
let ether = HttpEther(
  url: URL(string: "https://example.com/portal")!, token: { ProcessInfo.processInfo.environment["PORTALS_TOKEN"] })
let thermostat = try await core.open("thermostat", over: ether)
print(try await thermostat.call("get", ["target"]) ?? "nothing")
thermostat.close()
```

`HttpEther` connects to a portal over HTTP, as described by [the "Over HTTP" section of the paradigm](https://github.com/ceil-portals/portals-paradigm#over-http). Such a portal is, for example, a server built with the portals library for TypeScript. The portal is always the host: you enter the names that it exposes, and the portal can call your actions only in its responses.

- Each frame is sent as the body of one `POST` request to the portal's address, packed in the format that you choose with `format`. With `.json`, the default, the body is the frame as JSON text, with `Content-Type: application/json`. With `.cbor`, the body is the bytes that the core packs, the paradigm's CBOR form, sent with no conversion and with `Content-Type: application/cbor`. The portal must read the format that you choose.
- The body of a `2xx` response is one frame, packed in the same format, or empty. At most 1,048,576 bytes of it are read: a longer body is discarded, and the response is then handled like a response with an empty body. The body of any other response is not read.
- `token` is called before every request, and the value that it returns is sent as `Authorization: Bearer <token>`. If it returns nil, or if you pass no `token`, the request has no `Authorization` header.
- The token is sent only to the portal's address: redirects are never followed, and a request that gets a redirect response fails.
- `401`, `403`, `404` or `415` means that the portal rejects this client. A portal responds with `415` if it does not read frames packed in the format that you chose. The ether sends no further requests, and every connection on it ends with `denied` and a message that includes the status, such as `the portal rejects this client: HTTP 401`. That error is passed to the connection's `onClose`, or thrown by an `open` that is still waiting.
- A request also fails if its response has any other status that is not `2xx`, or if no response arrives. The connection's newest frame is then sent again after `retryDelay`, 1 second by default, and a frame that the core sends in the meantime waits until then.
- A frame from the portal arrives only in a response, so the ether polls. Each connection, identified by the `from` and `to` of its frames, has at most one request in flight. If no frame is waiting, a connection's newest frame is sent again `pollInterval` after its last response, 1 second by default. A request that gets no response within `requestTimeout` fails. `requestTimeout` must be longer than the time that the portal holds a request open until it has something to send (long polling): the default of 90 seconds allows a hold of up to 60 seconds.
- A frame that carries entries (calls or replies) is sent immediately: it replaces the connection's in-flight request, which is cancelled. No entry is lost, because the newest frame carries every entry that is not acknowledged yet, and the portal resends the entries that this side has not acknowledged. A frame that only acknowledges entries waits for the response to the in-flight request, and is replaced by a newer frame if the core sends one while it waits. A frame that is identical to the in-flight one is not sent again.
- The ended frame is sent immediately, and is resent only while its request fails. A connection is polled until its ended frame has been sent, or until a response carries the ended frame.
- When the core detaches the ether, the frames that were already passed to it are still sent, and every other request is cancelled.

`session` is the `URLSession` that sends the requests. The default is `URLSession.shared`.

### Bluetooth LE

```swift
import CeilPortalsBle

let lamp = try await core.open("lamp", over: BleEther(name: "Lamp"), timeout: .seconds(20))
```

`name` is the name the device advertises, or the beginning of it. When the core attaches the ether, the ether looks for the device: while Bluetooth is on, it scans, picks the first device whose advertised name begins with `name`, connects, and subscribes to the device's portals service. Give `open` enough time for this. A frame sent before the device is ready is dropped, and the core resends it within one resend interval.

The device has one primary service, `7cbf0001-c9bd-463f-8789-e53d718f0ac1`, with two characteristics: `7cbf0002-c9bd-463f-8789-e53d718f0ac1`, which the ether writes to without response, and `7cbf0003-c9bd-463f-8789-e53d718f0ac1`, which notifies. A frame travels as packets. Each packet is one write or one notification, no longer than the connection carries at a time, and consists of a first byte followed by bytes of the frame. In the first byte, bit `0x80` marks the packet that ends the frame, and the low seven bits are the packet's position in the frame, counting from 0. A frame is split into at most 128 packets, so on a connection that carries 20 bytes at a time, the largest frame is 2,432 bytes. A frame that arrives can be up to 65,536 bytes. `BlePackets.cut` and `BleJoined` implement these rules, with no Bluetooth code.

When the medium ends, every connection on the ether ends with `gone` and one of these reasons, which is passed to its `onClose`, or thrown by an `open` that is still waiting:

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
- `send` sends one frame. The core calls it at the end of a run of the main actor, once for each connection that has something to send. When a connection ends, the core sends the ended frame immediately, after what the connection still has to send. `send` may drop a frame that it cannot send, and may replace a frame that is not sent yet with the next one of the same connection: a later frame carries the calls and replies that are not acknowledged. The ended frame is sent only once.
- `detach` releases the medium once the frames sent before it have left.
- `who` is the sender's identity, as reported by the ether, or empty if the ether identifies nobody. It must not change while a connection is open.
- `onlyResponds` is true if this side can send only in the response to a frame that arrives, as a server over HTTP. The default is false.

Passing an empty frame to `receive`, as if it had arrived, makes the core immediately resend the calls and replies that are not acknowledged on the ether, instead of at its next resend interval. A medium that may have lost frames passes one when it is back.

The core usually calls `send` after `receive` has returned, and it does not send a frame for every frame that arrives: one that only acknowledges calls and replies gets no frame in return.

Two more rules apply to an ether whose `onlyResponds` is true:

- It holds each request until `send` is called with a frame of the same connection, and responds with that frame. If that takes longer than the medium allows, it responds without a frame.
- Its `send` drops a frame for which no request is open. While calls or replies of this side are not acknowledged, the core responds with them to every frame of their connection, because the frame that carried them may have been dropped, or its response lost. If the ended frame was dropped, the next frame of its connection gets another one in return, with the code `gone`.

A medium that serves many peers, and that names are exposed over, conforms to `PortalsMedium`:

- `host` is given `arrived`, which receives each frame that a peer sends while the peer's ether is not attached, together with that ether, and `ended`, to call when the medium ends on its own. When `ended` is called, the core unexposes every name exposed over the medium.
- `unhost` stops hosting.

Each side accepts the frames of a connection from one sender only: the same ether object, with the same `who`. For a host, it is the sender that began the connection, and for a visitor, the sender that accepted it. The core drops every other frame of the connection, and sends nothing in return. So a medium must pass the same ether object to `arrived` for every frame of a peer. The core holds that ether for as long as it holds a connection that began on it.

```swift
@MainActor public protocol PortalsEther: AnyObject {
  var who: String { get }  // empty if the ether does not implement it
  var onlyResponds: Bool { get }  // false if the ether does not implement it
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

The core reads and writes every frame as bytes, in the paradigm's CBOR form. A custom ether whose medium carries text, such as a WebSocket, can carry the paradigm's JSON text instead. `JsonPackager` converts between the two forms, and `HttpEther` uses it when its format is `.json`:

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

A reply whose payload has no JSON form, such as a map whose keys are not strings, is packed as the error `failed`, with the message `the value has no JSON form`. Text that is a frame with a part that cannot be read, such as a `sync` that is not a number, still unpacks, so that the core applies the paradigm's rules to that part. If a payload is nested deeper than the [`maxDepth`](#the-limits) of the core, or holds a number too large for a 64-bit float, such as `1e999`, only its call fails, with `failed`, and the connection stays open. Text that is nested deeper than 1,024 levels is not a frame. Both functions are safe to call from any thread.

An object with the key `v` is a [frame of another version](#frames-of-another-version), whatever the value of the key is. If its `from` and its `to` are ids, `unpack` returns a frame with these two ids, and converts nothing else in the object. Pass it to `receive` like any other frame.

## A space

A space is the standard type that a name can be exposed with: organised data and functions. It has a schema, and its properties are read with `get`, written with `set` and called with `call`, each by path, a list of property names. Its reply to `@describe` includes `type: "space"`. The schema's shape and the rules of the four actions are in [the space README of the C library](https://github.com/ceil-portals/portals-c/blob/v0.2.0-beta.1/space/README.md).

`openSpace` enters a space and returns two things: a `SpaceRemote`, which calls the space's actions for you, by path, and the `HostSide` of the connection:

```swift
let (thermostat, host) = try await core.openSpace("thermostat", over: ether)
print(try await thermostat.get() ?? "nothing")                    // every value
print(try await thermostat.get(["limits", "high"]) ?? "nothing")  // the value at ["limits", "high"]
try await thermostat.set(["target"], 22)
print(try await thermostat.call(["nudge"], 2) ?? "nothing")       // the result of nudge
print(try await thermostat.schema(["target"]) ?? "nothing")       // the node of target in the schema
host.close()
```

A path such as `["limits", "high"]` lists the property names from the space down, and the empty path `[]` is the space itself. `schema`, `get`, `set` and `call` each send the action of the same name, with the payload that the space type defines, and throw the space's errors unchanged:

- `schema(path)` sends `schema` with no payload, and returns the node at the path, found by `key` among the `children` of each node. If no node is at the path, it throws `unknown`. The path is optional and defaults to `[]`: `schema()` returns the whole schema.
- `get(path)` sends `get` with the path, and returns the value there. The path is optional and defaults to `[]`: `get()` returns every value.
- `set(path, value)` sends `set` with `[path, value]`. A nil value is sent as null.
- `call(path, payload)` sends `call` with `[path, payload]`, and returns the function's result. The payload is optional: if you pass none, it sends `[path]`. To send null as the payload, pass `NSNull()`.

`observe(_:_:)` calls your function with the value at a path, as `get` returns it, after each change at the path, above it or under it. With `["limits"]`, your function is called after a change at `["limits", "high"]`, at `["limits"]` or at `[]`, and not after one at `["celsius"]`. `observe` returns once the space has accepted the observation, with the function that stops it:

```swift
let stop = try await thermostat.observe(["limits"]) { limits in
  print(limits ?? "nothing")  // the value at ["limits"], after each change
}
// ...
await stop()
```

- The space must have the action `observe`. With a space that does not have it, `observe` throws `unknown`.
- The space notifies a visitor of a change by calling the visitor's action `changed` with the path that changed. `openSpace` provides that action. On a remote created without `subscribe` (see below), `observe` throws `unknown` with `this remote is not notified of changes: enter the space with openSpace`, and sends nothing.
- Your function is not called at the start. After you call `stop()`, it is not called again. `stop()` never throws.
- Functions that observe one path share one observation: the remote sends `observe` with `[path]` for the first, and with `[path, true]` when the last one stops. That call of `stop()` returns once the space has replied.
- Notifications that arrive while the value is being read result in one more read, after it. A read that fails calls no function.

`openSpace(_:over:description:type:actions:timeout:onClose:)` accepts the same arguments as `open`, and adds the action `changed` to your `actions`. If your `actions` include `changed`, it throws `failed` with `actions must not include "changed": openSpace provides it`, and enters nothing. If you pass no `timeout`, the default of `open`, 10 seconds, applies. `close()` on the `HostSide` that it returns closes the connection.

For a connection that you entered with `open`, create the remote with `SpaceRemote(_:subscribe:)`. Its first argument sends one action of the space with its payload and returns the result, as `HostSide.call` does. To observe over such a connection, provide the action `changed` yourself, and pass `subscribe`: it is called once, when the remote is created, with the function that receives each notification, and your action `changed` passes its payload to that function:

```swift
var notify: (@MainActor (Any?) -> Void)?
let host = try await core.open("thermostat", over: ether, actions: [
  "changed": { path in
    notify?(path)
    return nil
  }
])
let thermostat = SpaceRemote({ action, payload in try await host.call(action, payload) }, subscribe: { notify = $0 })
```

`subscribe` is optional: a remote created without it can do everything except observe.

To expose a space, expose its actions with `type: "space"`, as in `try home.expose("thermostat", over: medium, type: "space", allow: .everyone, actions: actions)`, where `actions` contains `schema`, `get`, `set` and `call`, and `observe` if the space can be observed. A space with `observe` calls `visitor.call("changed", path)` after each change, for every visitor that observes the path that changed, a path above it or a path under it. The rules of `observe` are in [the space README of the TypeScript library](https://github.com/ceil-portals/portals-ts/blob/v0.2.0-beta.1/space/README.md#change-notifications-observe).

## The limits

A core has these limits. Your code can set the last one, `maxDepth`. The others are fixed at build time: your code cannot change them.

| Limit | Value |
| --- | --- |
| Names one core exposes at the same time | 4 |
| Connections at the same time, entered and hosted together | 64 |
| The largest frame the core sends | 16,384 bytes |
| Unacknowledged calls and replies, per connection | 16,384 bytes |
| Calls of the other side that have no reply yet, per connection: their actions are running, or their replies wait for space | 256 |
| The longest visitor id the core holds | 36 bytes |
| The time after which a visitor that sends nothing is quiet: a new visitor replaces it when no slot is free | 8 resend intervals, which is 8 seconds by default |
| Arrays and dictionaries nested in each other, in a payload or a result (`maxDepth`) | 64 levels by default |

One core uses about 1.1 MB of memory, most of it for the queues of its 64 connections.

A payload or result must fit in one frame: a little under 16,384 bytes. The reply to `@describe` must fit too: if a name has more actions than fit, `@describe` fails with `failed`. A call that does not fit in its connection's queue of unacknowledged calls and replies throws `failed` with `the call could not be queued` immediately: it does not wait for space. A reply that does not fit there does wait: the core keeps it, and sends it once the other side has acknowledged the entries queued before it. A reply whose connection ends first is dropped. A call that arrives while 256 calls of its connection have no reply fails with `failed` and `limit reached: a connection can have at most 256 calls without a reply`, and its action does not run. If there is no space for that reply either, the connection ends with `gone` and the same message.

If your data is nested deeper than 64 levels, create the core with a higher limit:

```swift
let core = PortalsCore(maxDepth: 256)
```

`maxDepth` must be from 1 to 512. It applies to what the core sends and to what it receives, whether the ether carries frames as bytes or as JSON text. A payload or a result that is nested deeper is neither sent nor read: its call fails with `failed`, and the connection stays open. The two sides of a connection can have different limits, so set a limit that is high enough on both. `set` and `call` of a space send the value in an array with its path, which is one more level. The other side decides how deep the values that it sends are nested, so do not set a higher limit than your data needs.

## Platforms

macOS 14 and later, and iOS 17 and later, on the iPhone and the iPad. `ProgramEther` and `StdioEther` are available on the Mac only.

## The C files

`portals-c` is the C library's repository, a git submodule. The package builds the portals core from its `core/src` (`portals.h`, `portals.c` and `cbor.c`) and the JSON packager from its `packager-json/src` (`portals_json.h` and `portals_json.c`), all unchanged. `cbor.c` is the core's packager, the code that packs frames into bytes and unpacks them. It packs frames as CBOR, so the other side of a connection must pack them the same way, unless the ether carries frames as JSON text. `portals_json.c` is the JSON packager, which converts a frame between the core's bytes and the paradigm's JSON text, for `JsonPackager` and `HttpEther`. It uses no heap, and also needs `strtod` and `snprintf` from the C library. `Sources/CPortals` holds `shim.c`, which creates a core for Swift with this package's function table: frames are sent through the ether of their link, `allow` is the rule the name was exposed with, and a connection that ends first sends what it still has to send. Swift holds a pointer to the core and never reads its fields.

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

For a space, such as the `thermostat` from the C library's README, `CeilPortalsTry` prints one line for each of these requests, after `@describe`. A code in parentheses is the error that the request is expected to fail with.

1. The `schema`.
2. `get []`, which returns every value.
3. A `get` of each property in the schema, except the functions.
4. A `set` of the first writable number to one more than its value, then a `get` of it again.
5. A `set` of the first value that is not writable, to the value it has (`denied`).
6. A `get` of `["nothing"]` (`unknown`).
7. A `set` of 1 on the first object (`denied`).
8. A `call` of the first function with 1, then a `get` of it (`denied`).
9. A `call` of the first value (`denied`).

It exits with 0 when every reply is the expected one, and with 1 otherwise.

`swift run CeilPortalsTry --http <url> <name>` enters a name that the portal at `<url>` exposes over HTTP. It prints the reply to `@describe`, and for a space also its `schema` and the result of `get` with an empty path, each as one line of JSON, and then closes the connection. It exits with 0, or with 1 if entering or a call fails. If the environment variable `PORTALS_TOKEN` is set, its value is sent as the token:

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
- the ethers for programs: a program started by its name in `PATH`; another copy of this program, which this one starts, exposing over `StdioEther`, with its standard error forwarded; one more copy that only waits for its standard input to end; and one whose standard output is not read.

It prints one line for each check and a final line with the count, and exits with 1 if a check fails. `swift test` runs the tests of the Swift API. They include tests of `SpaceRemote` and `openSpace` against a space that runs inside the test process, tests of the core and of `JsonPackager` against the paradigm's test cases, tests of `HttpEther` against a portal that runs inside the test process, so no request leaves the process, tests of the deepest payloads that fit in a frame, and the fuzz tests described below. The paradigm's test cases are read from `examples.txt` and `examples.json` in [the paradigm's repository](https://github.com/ceil-portals/portals-paradigm). The tests look for that repository in the folder named by the environment variable `PARADIGM`, or else in a folder named `portals-paradigm` next to this repository. If the file cannot be read, the test fails with a message that includes the path it tried. The tests use XCTest, which comes with Xcode but not with the Command Line Tools alone. If `swift` uses the Command Line Tools, `swift test` fails with `unable to resolve module dependency: 'XCTest'`; this command runs the tests with Xcode's tools instead:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
```

The fuzz tests change the paradigm's test cases at random, and pass them to the code that reads what arrives: frames as JSON text, payloads, Bluetooth LE packets, and frames and sequences of frames that arrive at a core. The random numbers start from a fixed seed, so every run makes the same inputs. Each test makes 20,000 inputs, and the sequence test makes 2,000 frames. The environment variable `FUZZ_INPUTS` replaces the first number, and the second is a tenth of it:

```sh
FUZZ_INPUTS=1000000 swift test --filter 'FrameReaderTests|FrameSequenceTests'
```

This command builds every target with warnings as errors:

```sh
swift build --build-tests -Xswiftc -warnings-as-errors -Xcc -Wall -Xcc -Wextra -Xcc -Wpedantic -Xcc -Wconversion -Xcc -Werror
```

The `-Xcc -W` options are the ones that the C library's own tests are compiled with. Without them, the build does not report most warnings in the C files.

## Licence

MIT, see [LICENSE](LICENSE). Every source file states this in its first two lines.

The licence does not grant the right to use the name CEIL Portals, a trademark of ceil.dev. [The paradigm's `TRADEMARK.md`](https://github.com/ceil-portals/portals-paradigm/blob/main/TRADEMARK.md) explains when a program may state that it complies with CEIL Portals.
