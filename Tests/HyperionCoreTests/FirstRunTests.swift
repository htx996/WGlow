import Foundation
import Testing
@testable import HyperionCore

@Suite("First launch and upgrades")
struct FirstRunTests {
    private func withPreferences(_ body: (UserDefaults) throws -> Void) throws {
        let name = "WGlow.first-run.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        try body(store)
    }

    @Test func emptyAndDamagedProfilesNeverSelectADevice() throws {
        try withPreferences { store in
            for bytes in [nil, Data("invalid".utf8)] as [Data?] {
                store.set(bytes, forKey: "com.hyperionswift.config.v3")
                let profile = AppConfig.load(from: store)
                #expect(profile.needsSetup)
                #expect(profile.instances.isEmpty)
                #expect(profile.selectedInstanceID == nil)
                #expect(!profile.autoStartCaptureOnLaunch)
                #expect(throws: AppConfig.ConfigIOError.self) { try profile.validate() }
                profile.save(to: store)
                #expect(store.data(forKey: "com.hyperionswift.config.v3") == bytes)
            }
        }
    }

    @Test func permissionRestartKeepsFirstDevice() throws {
        try withPreferences { store in
            var profile = AppConfig.load(from: store)
            let device = LEDInstanceConfig(wled: WLEDServerConfig(host: "studio.local"))
            profile.instances.append(device)
            profile.selectedInstanceID = device.id
            profile.save(to: store)
            let restored = AppConfig.load(from: store)
            #expect(restored.needsSetup)
            #expect(restored.instances == [device])
            #expect(restored.selectedInstanceID == device.id)
            #expect(!restored.autoStartCaptureOnLaunch)
        }
    }

    @Test func existingProfileDoesNotTriggerSetup() throws {
        try withPreferences { store in
            var profile = AppConfig(autoStartCaptureOnLaunch: true)
            profile.instances[0].wled.host = "192.168.2.31"
            profile.save(to: store)
            let restored = AppConfig.load(from: store)
            #expect(!restored.needsSetup)
            #expect(restored == profile)
        }
    }

    @Test func hostAndPortAreSeparate() {
        for host in ["studio.local", "127.0.0.1", "192.168.0.50"] {
            #expect(WLEDServerConfig.isValidHost(host))
        }
        for host in ["", "http://studio.local", "studio.local:80", "a b", "user@device", "device/path"] {
            #expect(!WLEDServerConfig.isValidHost(host))
        }
    }
}
