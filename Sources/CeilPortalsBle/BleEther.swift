// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import CeilPortals
import CoreBluetooth

/// An ether to a device over Bluetooth LE. It finds the device by the name it advertises, writes packets to the
/// device's portals service and receives the device's packets from it (see `BlePackets`).
@MainActor public final class BleEther: PortalsEther {
  private let name: String
  private var device: Device?  // while attached

  /// Creates an ether to a device.
  ///
  /// - Parameter name: The name the device advertises, or the beginning of it.
  public init(name: String) {
    self.name = name
  }

  /// Starts looking for the device. It does not throw, because whether Bluetooth is available is known only a
  /// moment later. The ether is ready once the device is found, connected and subscribed to.
  public func attach(receive: @escaping @MainActor ([UInt8]) -> Void, ended: @escaping @MainActor (String) -> Void) {
    device = Device(name: name, receive: receive, ended: ended)
  }

  /// Sends a frame. It is dropped while the ether is not ready, and while more than 256 packets are waiting.
  public func send(_ frame: [UInt8]) {
    device?.send(frame)
  }

  /// No callback is called after this. Waiting packets still go out: the connection is cancelled 200 ms later.
  public func detach() {
    device?.letGo()
    device = nil
  }
}

/// The portals service and its two characteristics.
private enum Gatt {
  static let service = CBUUID(string: "7cbf0001-c9bd-463f-8789-e53d718f0ac1")
  static let input = CBUUID(string: "7cbf0002-c9bd-463f-8789-e53d718f0ac1")  // written without response
  static let output = CBUUID(string: "7cbf0003-c9bd-463f-8789-e53d718f0ac1")  // notifies
}

/// One attach, with its own central manager, so that a new attach is never disturbed by an old connection being
/// released. Its callbacks arrive on the main queue.
@MainActor private final class Device: NSObject, @MainActor CBCentralManagerDelegate, @MainActor CBPeripheralDelegate {
  private let name: String
  private var receive: (@MainActor ([UInt8]) -> Void)?  // nil once released
  private var ended: (@MainActor (String) -> Void)?  // nil once called, or once released
  private let central = CBCentralManager(delegate: nil, queue: .main)
  private var peripheral: CBPeripheral?  // the device, once found
  private var input: CBCharacteristic?
  private var ready = false  // `output` is subscribed to
  private var joined = BleJoined(capacity: 65_536)
  private var waiting: [[UInt8]] = []  // packets not written yet

  init(name: String, receive: @escaping @MainActor ([UInt8]) -> Void, ended: @escaping @MainActor (String) -> Void) {
    self.name = name
    self.receive = receive
    self.ended = ended
    super.init()
    central.delegate = self
  }

  func send(_ frame: [UInt8]) {
    guard ready, let peripheral, waiting.count <= 256 else { return }
    waiting += BlePackets.cut(frame, room: peripheral.maximumWriteValueLength(for: .withoutResponse))
    write()
  }

  func letGo() {
    receive = nil
    ended = nil
    if central.isScanning { central.stopScan() }
    guard let peripheral else { return }
    Task { [self] in
      try? await Task.sleep(for: .milliseconds(200))
      if central.state == .poweredOn { central.cancelPeripheralConnection(peripheral) }
    }
  }

  /// Writes the waiting packets, as many as CoreBluetooth accepts at the moment.
  private func write() {
    guard let peripheral, let input else { return }
    while !waiting.isEmpty, peripheral.canSendWriteWithoutResponse {
      peripheral.writeValue(Data(waiting.removeFirst()), for: input, type: .withoutResponse)
    }
  }

  /// Called when the ether ends on its own. `ended` is called once, and not after the device was released.
  private func end(_ reason: String) {
    let ended = self.ended
    self.ended = nil
    ended?(reason)
  }

  // ── CoreBluetooth callbacks ───────────────────────────────────────────────

  func centralManagerDidUpdateState(_ central: CBCentralManager) {
    switch central.state {
    case .poweredOn where peripheral == nil:
      // Every advertisement is received, not only a device's first: its name may arrive in a later one.
      central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
      Task { [weak self] in
        try? await Task.sleep(for: .seconds(15))
        guard let self, peripheral == nil else { return }
        end("no Bluetooth device named \"\(name)\" was found")
      }
    case .poweredOff: end("Bluetooth is off")
    case .unauthorized: end("this app is not allowed to use Bluetooth")
    case .unsupported: end("Bluetooth is not supported on this device")
    case .resetting where peripheral != nil: end("the Bluetooth connection ended")
    default: break
    }
  }

  func centralManager(
    _ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any],
    rssi _: NSNumber
  ) {
    let advertised = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name
    guard self.peripheral == nil, advertised?.hasPrefix(name) == true else { return }
    central.stopScan()
    self.peripheral = peripheral
    peripheral.delegate = self
    central.connect(peripheral)
  }

  func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    peripheral.discoverServices([Gatt.service])
  }

  func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
    end("could not connect to \"\(name)\"")
  }

  func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
    end("the Bluetooth connection ended")
  }

  func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    guard let service = peripheral.services?.first(where: { $0.uuid == Gatt.service }) else {
      return end("\"\(name)\" has no portals service")
    }
    peripheral.discoverCharacteristics([Gatt.input, Gatt.output], for: service)
  }

  func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
    let found = service.characteristics ?? []
    input = found.first { $0.uuid == Gatt.input && $0.properties.contains(.writeWithoutResponse) }
    let output = found.first { $0.uuid == Gatt.output && $0.properties.contains(.notify) }
    guard input != nil, let output else { return end("\"\(name)\" has no portals service") }
    peripheral.setNotifyValue(true, for: output)
  }

  func peripheral(
    _ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?
  ) {
    guard error == nil, characteristic.isNotifying else { return end("could not connect to \"\(name)\"") }
    ready = true
  }

  func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
    guard characteristic.uuid == Gatt.output, let value = characteristic.value, let receive else { return }
    if let frame = joined.take([UInt8](value)) { receive(frame) }
  }

  func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
    write()
  }
}
