# Portals in Swift

Portals lets one program call the functions of another by name, over a pipe, a USB cable, Bluetooth or any other medium. A program exposes actions under a name, another enters that name and calls them, and each call ends with a value or an error. This package is portals in Swift, for the Mac, the iPhone and the iPad: the portals core in C, run from Swift, and the ethers that carry its frames. The core complies with CEIL Portals, version 1.

## The products

| Product | What it holds |
| --- | --- |
| `CeilPortals` | The core, `PortalsCore`; the values a call carries; a medium in memory; and the ethers that need nothing beyond Foundation: two named pipes, a program this side starts, the program that started this one, and a USB serial port |
| `CeilPortalsBle` | The Bluetooth LE ether. It is a product of its own, so that an app without Bluetooth does not link CoreBluetooth |

A package takes it by its address, and a target takes the products by name:

```swift
dependencies: [
  .package(url: "https://github.com/ceil-portals/portals-swift", branch: "main")
],
targets: [
  .target(name: "MyApp", dependencies: [.product(name: "CeilPortals", package: "portals-swift")])
]
```

A file says `import CeilPortals`. The portals core in C comes with the package: the C library's repository is a git submodule of this one, in `portals-c`, and the Swift Package Manager fetches it by itself. A clone made by hand needs `git clone --recurse-submodules`, or `git submodule update --init` afterwards: without it, a build stops with `invalid custom path 'portals-c/core' for target 'CPortalsCore'`.

## Enter a name and call an action

The smallest program of [the portals libraries in C](https://github.com/ceil-portals/portals-c) exposes an action, `hello`, under the name `greeter`, and speaks on its standard input and output. On a Mac, this program starts it, enters `greeter` and calls `hello`:

```swift
import CeilPortals

let core = PortalsCore()
let greeter = try await core.enter("greeter", over: ProgramEther(command: "/path/to/greeter"))
print(try await greeter.call("hello") ?? "nothing")  // hello
greeter.close()
```

`enter` waits until the host lets the visitor in, and gives the host's side as the visitor sees it, a `HostSide`: `call` calls one of the host's actions and waits for what it comes to, and `close()` leaves.

## Expose actions and say who gets in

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

Here both sides are in one program, over a medium in memory. `expose` takes the name, the medium, who may enter, and the actions. An action is handed the payload of the call and the `Visitor` who made it, and what it gives back is what the call comes to.

## Who gets in

Nobody, unless the program says so. `allow` is asked for every call into the name, entering first (the call `@enter`), with what the medium says about the caller and the action called, and a call it answers false is answered `denied`. A name exposed with no `allow` lets nobody in: every visitor is answered `denied`. `.everyone` lets everyone in, for a program that means to. A rule of the program's own is written as:

```swift
allow: Allow { who, action in who == "alice" || action == "@enter" || action == "hello" }
```

Here `alice` may call every action, and anyone else may enter and call `hello`. Entering is a call too, `@enter`: a caller the rule refuses it is not let in, whatever else the rule would let them call. `@describe` is asked about like any other action. `who` is what the medium says about the far side: on a medium that says nothing, such as a pipe, it is empty.

## Names

A name something is exposed under is an id in the frames: 1 to 36 visible ASCII characters, from `!` to `~`. The core takes no other: for one, `expose` and `enter` throw `failed` and `"<name>" is not an id: an id is 1 to 36 visible ASCII characters, from ! to ~`.

One core exposes up to 4 names at once, and holds up to 16 connections at once, entered and hosted together. When every place is taken, `expose` throws `failed` and `every place is taken: one core exposes 4 names at once`, and `enter` throws `failed` and `every place is taken: one core holds 16 connections at once`. A name that is exposed already makes `expose` throw `failed` and `"<name>" is exposed already`.

## Calls, values and errors

Everything runs on the main actor. A payload and a result are values as Foundation reads JSON: `NSNull`, true and false, numbers, text, lists, and maps with text keys. `nil` is no payload, or no value. What fails throws a `PortalError`: its `code`, a `String`, is `denied`, `unknown`, `failed`, `gone` or `timeout`, and its `message` is what came with it, or empty. An action that throws a `PortalError` with one of these codes ends its call with that code and message; any other code, and anything else it throws, ends the call `failed`. A call to an action that is not there is `unknown`.

An action exposed under a name is an `Action`: `(Any?, Visitor) async throws -> Any?`, on the main actor. An action a visitor brings is a `VisitorAction`: `(Any?) async throws -> Any?`. `expose` takes its actions as an `Actions`, and `enter` as a `VisitorActions`. Each is written in place as a dictionary literal, as above, or kept in a variable and filled by name:

```swift
var actions: Actions = [:]
actions["hello"] = { _, visitor in "hello, \(visitor.who)" }
try home.expose("greeter", over: medium, allow: .everyone, actions: actions)
```

A name set to `nil` has its action taken out.

A call waits for its answer for as long as its connection lives: the core says it again until the other side confirms it, through lost frames and a medium that drops and comes back, and the other side runs it once. A call that waits when its connection ends throws `gone`. `call(_:_:timeout:)` takes a wait of the caller's own: when it runs out, the call throws `timeout`, and it is not taken back: it may still arrive and run, and its answer is dropped. `enter` waits 10 seconds unless it is given another `timeout`, and when it gives up it leaves, so that nothing of it stays on the other side.

## The two sides

`enter(_:over:actions:timeout:onClose:)` brings `actions` for the host to call back, each handed the payload. `onClose`, handed a `PortalError`, is told when the connection ends by anything but the visitor's own `close()`. The `over` of a `HostSide` says why it ended, and is nil while it stands.

`expose(_:over:description:type:allow:actions:onOpen:onClose:)` makes a `Visitor` of each far side that enters. `visitor.name` is the name it entered, `visitor.who` what the medium says about it, `visitor.call` calls an action it brought, and `visitor.close()` ends the visit. `onOpen` is told when a visitor has come in, and `onClose`, handed the `Visitor` and a `PortalError`, when one is gone by anything but a `close()` or an `unexpose` of this side's; a call to a visitor who is gone fails at once. `unexpose(_:)` takes the name back: its visitors get the ended frame, and so does a far side that was let in and has not come in yet. A visitor who goes away without leaving is not seen to go: its visit stands until the core needs its place for another.

The core answers `@describe` itself: `{ "id": "greeter", "description": "...", "actions": {} }`, with the description given to `expose`, or an empty one. It lists no actions. Given a `type`, such as `env`, it says the type too.

A core attaches an ether at the first `enter` over it, and detaches it when nothing of the core's is on it any more. `core.detach(ether)` drops an ether at once: every connection on it ends with `gone`. A name is exposed over a medium of many far sides, each on an ether of its own: the core attaches the ether of a far side when a frame of it arrives, and keeps it from the frame that lets the far side in, while its visit stands. A far side that was let in and sends nothing more is let go after 8 seconds. A far side on any other ether the core has attached may enter a name it exposes too. While an ether is attached or a name is exposed, the core says again once a second what the other side has not confirmed.

A core lives while a variable holds it, or while a connection of its stands. One that nothing holds is gone at once, and so is what it exposed: `try PortalsCore().expose(...)` leaves nothing exposed.

## The ethers

| Ether | What it reaches | Product |
| --- | --- | --- |
| `PipeEther(toProgram:fromProgram:)` | A program on this computer, over two named pipes | `CeilPortals` |
| `ProgramEther(command:arguments:environment:)` | A program this side starts, such as `ssh`, over its standard input and output. On a Mac only | `CeilPortals` |
| `StdioEther()` | The program that started this one, over this program's own standard input and output: an ether, and a medium to expose over. On a Mac only | `CeilPortals` |
| `UsbEther(port:)` | A device on a USB serial port | `CeilPortals` |
| `LocalMedium` | Cores in one program: a medium to expose over, and `ether(who:)`, an ether of it for each core that enters | `CeilPortals` |
| `BleEther(name:)` | A device over Bluetooth LE | `CeilPortalsBle` |

### The pipe

Each frame goes behind its length in two bytes, high byte first. The program is started first, reading `<base>.in` and writing `<base>.out`, for example `program < sensor.in > sensor.out`: its shell waits until `PipeEther` opens the two, which it does when the core attaches it. When nothing reads `<base>.in` yet, `enter` throws `gone`. When the program ends, every connection on the ether ends with `gone` and the reason, told to its `onClose`.

On macOS, `poll()` never says that the writer of a named pipe left. A program that waits in `poll()` before it reads would not see the visitor go: give it its input through `cat`, as in `cat sensor.in | program > sensor.out`.

### A program this side starts

```swift
let ether = ProgramEther(command: "/usr/bin/ssh", arguments: ["-T", "you@host", "--", "/path/to/greeter"])
let greeter = try await core.enter("greeter", over: ether, timeout: .seconds(20))
```

Here the program is `ssh`, which runs the `greeter` on another computer and carries its standard input and output.

`command` is the program's path, such as `/usr/bin/ssh`, or a name with no `/` in it, such as `ssh`, which is looked for in the `PATH` the program gets: the one `environment` gives, else the app's own. On a Mac, `ProgramEther` starts the program when the core attaches it, and speaks to it over the program's standard input and output with the frames of the pipe: each behind its length in two bytes, high byte first. The program writes nothing else on its standard output. When the core detaches the ether, the program's input ends, and a program that does not end with it is ended half a second later. Each line the program writes on its standard error is written on this program's standard error as it comes. When the program ends by itself, every connection on the ether ends with `gone` and the last of those lines that is not blank, or `the program went away` when it wrote none. A program that cannot be started makes `enter` throw `failed`: for a name that is not in `PATH`, with `<command> could not be started: it is not in PATH`. Given `environment`, the program starts with the app's own environment plus the variables given, which win; given none, it inherits the app's environment as it is.

### The program that started this one

```swift
import CeilPortals

let core = PortalsCore()
let parent = StdioEther()
try core.expose("greeter", over: parent, allow: .everyone, actions: ["hello": { _, _ in "hello" }])
await parent.ended()
```

This is a whole program. Another program starts it and talks to it over its standard input and output: `ProgramEther` does, and so does the stream ether of the portals libraries in C and Rust. `StdioEther` carries the frames of the pipe over this program's own standard input and output. It is a medium, so the program that started this one can enter what this one exposes, and an ether, so this one can enter what that one exposes. A program makes one.

From the first `expose` or `enter` over it, or from `ended()` where that comes first, standard output carries frames and nothing else: what the program writes there itself, such as with `print`, goes to its standard error, a line at a time. When a visit ends, both streams stay, and another visit can begin. `ended()` returns once standard input has ended, that is once whoever started the program let it go, and at once when it has ended already. Then every connection on it ends with `gone` and `the standard input ended`, and the names exposed over it are taken back.

### USB serial

```swift
let sensor = try await core.enter("sensor", over: UsbEther(port: "usbmodem"))
```

`port` is a path such as `/dev/cu.usbmodem1101`, or the beginning of a port's name in `/dev` after `cu.`: the first port that matches is opened, in raw mode, when the core attaches the ether. When none matches, `enter` throws `failed` and `no USB port named <port> was found: is the device plugged in?`. The frames travel as over the pipe, and nothing else may be written on the port. When the device goes away, every connection on the ether ends with `gone`, told to its `onClose`.

### Bluetooth LE

```swift
import CeilPortalsBle

let lamp = try await core.enter("lamp", over: BleEther(name: "Lamp"), timeout: .seconds(20))
```

`name` is the name the device advertises, or the beginning of it. When the core attaches the ether, the ether looks for the device: while Bluetooth is on, it scans, takes the first device whose advertised name begins with `name`, connects, and subscribes to the device's portals service. Give `enter` time for that. A frame that leaves before the device is ready is dropped, and the core says it again within a second.

The device has one primary service, `7cbf0001-c9bd-463f-8789-e53d718f0ac1`, with two characteristics: `7cbf0002-c9bd-463f-8789-e53d718f0ac1`, which the ether writes to without response, and `7cbf0003-c9bd-463f-8789-e53d718f0ac1`, which notifies. A frame travels as packets, each one write or one notification of at most what the connection carries at a time: a first byte, then bytes of the frame. In the first byte, bit `0x80` says that the frame ends with this packet, and the low seven bits are the packet's place in the frame, from 0. A frame takes at most 128 packets, so on a connection that carries 20 bytes at a time the largest frame is 2,432 bytes. A frame that arrives may be up to 65,536 bytes. `BlePackets.cut` and `BleJoined` are these rules, with no Bluetooth in them.

When the medium ends, every connection on the ether ends with `gone` and one of these reasons, told to its `onClose`, or thrown by an `enter` that waits:

- `Bluetooth is off`
- `this app is not allowed to use Bluetooth`
- `there is no Bluetooth here`
- `no Bluetooth device named "<name>" was found`, after 15 seconds of looking
- `could not connect to "<name>"`
- `"<name>" has no portals service`
- `the Bluetooth connection ended`

When the core detaches the ether, what waits to be written still leaves, and the connection is cancelled 200 ms later. An app that uses `BleEther` needs `NSBluetoothAlwaysUsageDescription` in its `Info.plist`.

### A medium in memory

`LocalMedium` joins cores in one program, for trying portals out and for tests: one core exposes over the medium, and each other enters over `medium.ether(who:)`, an ether of it of its own. The medium says the far side of that ether is `who`. A frame arrives a turn later, on the main actor.

### An ether or a medium of your own

An ether conforms to `PortalsEther`: `attach` starts its medium and is told where the frames that arrive go and what to call when the medium ends by itself, `send` carries one frame out, and `detach` lets the medium go once what was sent before has left. `who` is what the medium says about the far side, or empty. An empty frame handed on as one that arrived makes every connection on the ether say where it stands, also one with nothing to be confirmed: a medium that may have lost what was said hands one when it is back.

A medium of many far sides, which names are exposed over, conforms to `PortalsMedium`: `host` is told where a frame goes that a far side sends while its ether is not attached, with that far side's ether, and what to call when the medium ends by itself: then every name exposed over it is taken back. `unhost` ends that.

```swift
@MainActor public protocol PortalsEther: AnyObject {
  var who: String { get }  // empty when the ether leaves it out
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

## An env

An env is the standard type of what is exposed: it has a schema, and it is read with `get`, written with `set` and called with `call`, each by path, a list of names. It says `type: "env"` when it describes itself. This package has no helper for it: a program calls the four actions itself, `try await thermostat.call("schema")`, `try await thermostat.call("get", ["target"])`, `try await thermostat.call("set", [["target"], 22])`, and exposes one by exposing them, with `type: "env"`. The schema's shape and the rules of the four actions are in [the env README of the C library](https://github.com/ceil-portals/portals-c/blob/main/env/README.md).

## The limits

The package builds the core with these. They are fixed in its build: a program that uses the package cannot change them.

| Limit | Value |
| --- | --- |
| Names one core exposes at once | 4 |
| Connections at once, entered and hosted together | 16 |
| The largest frame the core sends | 16,384 bytes |
| Calls and replies not confirmed yet, per connection | 16,384 bytes |
| The longest visitor id the core holds | 36 bytes |
| A visitor heard from in none of the last 8 seconds is quiet, and gives its place to a new visitor when every place is taken | 8 seconds |

One payload or result has to fit one frame: a little under 16,384 bytes. A call that finds no room among its connection's calls and replies not confirmed yet throws `failed` and `the call could not be queued` at once: it does not wait for room. An answer that finds no room there does wait: the core keeps it, and says it once the other side has confirmed what was there before it. An answer whose connection ends first is dropped.

## Platforms

macOS 14 and later, and iOS 17 and later, on the iPhone and the iPad. `ProgramEther` and `StdioEther` are on the Mac only.

## The C files

`portals-c` is the C library's repository, a git submodule. The package builds the portals core from its `core/src`: `portals.h`, `portals.c` and `cbor.c`, as they are there. `cbor.c` is the core's packager: it writes frames as CBOR, so the other side of a connection packs them the same way. `Sources/CPortals` holds `shim.c`, which makes a core for Swift with this package's table: frames leave through the ether of their link, and `allow` is the one the name was exposed with. Swift holds a pointer to the core and never looks inside it.

## Try it

`CeilPortalsTry` starts a program that speaks on its standard input and output, enters a name it exposes, and prints one line for each thing it asks:

```sh
swift run CeilPortalsTry --run greeter /path/to/greeter
```

With the `greeter` of [the C library's README](https://github.com/ceil-portals/portals-c#readme), built, it prints what `@describe` comes to, and then what each action the host says it has comes to, called with no payload:

```
@describe: {"actions":{"hello":{}},"description":"says hello","id":"greeter"}
hello: "hello"
```

`swift run CeilPortalsTry <base> [name]` does the same over two named pipes, with a program that was started first and reads `<base>.in` and writes `<base>.out`. The name it enters is the last part of the path, or the word given after it. The program of `--run` is a path, or a name looked for in `PATH`. `--help` or `-h` prints how the try program is used.

For an env, such as the `thermostat` of the C library's README, the try program prints, after `@describe`, one line each: the `schema`; `get []`, every value; a `get` of each property in the schema but the functions; a `set` of the first writable number to one more than it holds, and a `get` of it again; a `set` of the first value that is not writable, to the value it holds (`denied`); a `get` of `["nothing"]` (`unknown`); a `set` of 1 on the first property that holds properties (`denied`); a `call` of the first function with 1, and a `get` of it (`denied`); and a `call` of the first value (`denied`). It exits with 0 when every answer is the one expected, and with 1 otherwise.

## Check it

```sh
swift run CeilPortalsChecks
swift test
```

`CeilPortalsChecks` checks the packet rules of the Bluetooth ether against the cases of the C library, `portals-c/ether-ble/conformance/packets.json`, the Swift face of the core, two cores in one program over a medium in memory, and the ethers of programs: a program started by its name in `PATH`, and this program started again by itself, which exposes over `StdioEther` and whose standard error is passed on, and once more as a program that only waits for its standard input to end. It prints one line for each check and a last line with the count, and exits with 1 when a check is wrong. `swift test` runs the tests of the Swift face. They use XCTest, which comes with Xcode and not with the Command Line Tools alone. Where `swift` uses the Command Line Tools, `swift test` stops with `unable to resolve module dependency: 'XCTest'`, and this runs the tests with Xcode's tools:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
```

## Licence

MIT, in [LICENSE](LICENSE). Every source file says so in its first two lines.

The licence does not give the name CEIL Portals, a trademark of ceil.dev. [The paradigm's `TRADEMARK.md`](https://github.com/ceil-portals/portals-paradigm/blob/main/TRADEMARK.md) says when a program may say it complies with CEIL Portals.
