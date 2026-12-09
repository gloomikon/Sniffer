import Testing
@testable import Sniffer

struct AndroidDevicesTests {
    @Test func parsesTheDeviceList() {
        let devices = AndroidDevices.parse("""
        adb server version (41) doesn't match this client (40); killing...
        * daemon not running; starting now at tcp:5037
        * daemon started successfully
        List of devices attached
        emulator-5554          device product:sdk_gphone64_arm64 model:sdk_gphone64_arm64 device:emu64a transport_id:1
        R5CT1234               device usb:1-1 product:x model:Pixel_8 device:shiba transport_id:2
        R5CT9999               unauthorized usb:1-2 transport_id:3
        emulator-5556          offline transport_id:4

        """)
        #expect(devices.map(\.id) == ["emulator-5554", "R5CT1234", "R5CT9999", "emulator-5556"])
        #expect(devices.map(\.state) == [.ready, .ready, .unauthorized, .offline])
        #expect(devices.map(\.name) == ["sdk gphone64 arm64", "Pixel 8", "R5CT9999", "emulator-5556"])
        #expect(devices.map(\.isEmulator) == [true, false, false, true])
    }

    @Test func noDevices() {
        #expect(AndroidDevices.parse("List of devices attached\n\n").isEmpty)
    }
}
