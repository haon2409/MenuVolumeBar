import AppKit
import CoreAudio
import AudioToolbox
import IOKit

// MARK: - AirPods Battery Monitor Service

final class AirPodsBatteryMonitor {
    static let shared = AirPodsBatteryMonitor()

    private var timer: Timer?
    var onBatteryUpdate: ((CGFloat?) -> Void)?

    private init() {}

    func startMonitoring(interval: TimeInterval = 10.0) {
        stopMonitoring()
        fetchAndPublishBattery()

        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.fetchAndPublishBattery()
        }
    }

    func stopMonitoring() {
        timer?.invalidate()
        timer = nil
    }

    func fetchBatteryLevels() -> (left: Int?, right: Int?, case: Int?) {
        print("🔍 [AirPodsMonitor] Bắt đầu đọc dữ liệu pin...")
        
        let jsonLevels = fetchBatteryFromSystemProfilerJSON()
        if jsonLevels.left != nil || jsonLevels.right != nil || jsonLevels.case != nil {
            print("✅ [AirPodsMonitor] Lấy pin thành công từ JSON: L:\(jsonLevels.left ?? -1)% R:\(jsonLevels.right ?? -1)% C:\(jsonLevels.case ?? -1)%")
            return jsonLevels
        } else {
            print("⚠️ [AirPodsMonitor] JSON không có dữ liệu pin AirPods.")
        }

        let textLevels = fetchBatteryFromSystemProfilerText()
        if textLevels.left != nil || textLevels.right != nil || textLevels.case != nil {
            print("✅ [AirPodsMonitor] Lấy pin thành công từ Text: L:\(textLevels.left ?? -1)% R:\(textLevels.right ?? -1)% C:\(textLevels.case ?? -1)%")
            return textLevels
        } else {
            print("⚠️ [AirPodsMonitor] Text fallback không có dữ liệu.")
        }

        let ioKitLevels = fetchBatteryFromIOKit()
        print("ℹ️ [AirPodsMonitor] Kết quả từ IOKit: L:\(ioKitLevels.left ?? -1)% R:\(ioKitLevels.right ?? -1)% C:\(ioKitLevels.case ?? -1)%")
        return ioKitLevels
    }

    private func fetchAndPublishBattery() {
        let levels = fetchBatteryLevels()

        let effectiveBattery: CGFloat?
        if let left = levels.left, let right = levels.right {
            effectiveBattery = CGFloat(min(left, right))
        } else if let left = levels.left {
            effectiveBattery = CGFloat(left)
        } else if let right = levels.right {
            effectiveBattery = CGFloat(right)
        } else {
            // Case battery is intentionally not used as earbud battery.
            effectiveBattery = nil
        }

        DispatchQueue.main.async { [weak self] in
            self?.onBatteryUpdate?(effectiveBattery)
        }
    }

    // MARK: - system_profiler JSON

    private func fetchBatteryFromSystemProfilerJSON() -> (left: Int?, right: Int?, case: Int?) {
        let task = Process()
        let pipe = Pipe()

        task.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        task.arguments = ["SPBluetoothDataType", "-json"]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()

            guard task.terminationStatus == 0 else {
                print("❌ [JSON Error] Process thoát với status code: \(task.terminationStatus)")
                return (nil, nil, nil)
            }

            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                print("❌ [JSON Error] Không thể parse dữ liệu Data sang Dictionary.")
                return (nil, nil, nil)
            }

            return findConnectedAirPodsBattery(in: root)
        } catch {
            print("❌ [JSON Exception] Lỗi thực thi Process: \(error.localizedDescription)")
            return (nil, nil, nil)
        }
    }

    private func findConnectedAirPodsBattery(in root: [String: Any]) -> (left: Int?, right: Int?, case: Int?) {
        guard let bluetoothData = root["SPBluetoothDataType"] as? [[String: Any]] else {
            print("❌ [Parse Error] Khung JSON thiếu key 'SPBluetoothDataType'")
            return (nil, nil, nil)
        }

        for controller in bluetoothData {
            let deviceLists = [
                controller["device_connected"] as? [[String: Any]],
                controller["device_not_connected"] as? [[String: Any]]
            ]

            for list in deviceLists.compactMap({ $0 }) {
                for deviceEntry in list {
                    for (deviceName, rawDevice) in deviceEntry {
                        
                        // In ra tên thiết bị tìm thấy để debug
                        print("📱 [Found Device]: \(deviceName)")
                        
                        let matched = isAirPodsName(deviceName)
                        print("   └─ Tên khớp AirPods? -> \(matched)")
                        
                        guard matched, let device = rawDevice as? [String: Any] else {
                            continue
                        }

                        let left = percentage(from: device["device_batteryLevelLeft"]) ?? percentage(from: device["batteryLevelLeft"])
                        let right = percentage(from: device["device_batteryLevelRight"]) ?? percentage(from: device["batteryLevelRight"])
                        let chargingCase = percentage(from: device["device_batteryLevelCase"]) ?? percentage(from: device["batteryLevelCase"])
                        let mainBattery = percentage(from: device["device_batteryLevel"]) ?? percentage(from: device["batteryLevel"])

                        print("   └─ Dữ liệu đọc được -> L:\(String(describing: left)), R:\(String(describing: right)), Case:\(String(describing: chargingCase))")

                        if left != nil || right != nil || chargingCase != nil {
                            return (left, right, chargingCase)
                        } else if mainBattery != nil {
                            return (mainBattery, mainBattery, chargingCase)
                        }
                    }
                }
            }
        }

        print("⚠️ [Parse Warning] Không tìm thấy thiết bị AirPods nào có thông tin pin.")
        return (nil, nil, nil)
    }

    private func percentage(from value: Any?) -> Int? {
        if let string = value as? String {
            // Some versions report "85 %", strip non-digits
            let digits = string.filter { $0.isNumber }
            guard let number = Int(digits), number >= 0, number <= 100 else {
                return nil
            }
            return number
        }

        if let number = value as? NSNumber {
            let value = number.intValue
            return value >= 0 && value <= 100 ? value : nil
        }

        return nil
    }

    private func isAirPodsName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.contains("airpods") ||
               lower.contains("beats fit pro") ||
               lower.contains("beats studio buds") ||
               lower.contains("beats studio pro")
    }

    // MARK: - system_profiler text fallback

    private func fetchBatteryFromSystemProfilerText() -> (left: Int?, right: Int?, case: Int?) {
        let task = Process()
        let pipe = Pipe()

        task.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        task.arguments = ["SPBluetoothDataType"]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()

            guard let output = String(data: data, encoding: .utf8) else {
                return (nil, nil, nil)
            }

            var left: Int?
            var right: Int?
            var chargingCase: Int?
            var inAirPodsBlock = false

            for rawLine in output.components(separatedBy: .newlines) {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                let lower = line.lowercased()

                if isAirPodsName(lower) && !lower.contains("battery") {
                    inAirPodsBlock = true
                } else if inAirPodsBlock && (line.isEmpty || (!line.hasPrefix(" ") && !line.hasPrefix("\t") && !lower.contains("battery") && !lower.contains("level"))) {
                    // Reset if we hit a blank line or a new device block
                    // Basic heuristic, might need refinement based on exact output
                }

                guard inAirPodsBlock else { continue }

                if lower.contains("left battery level") || lower.contains("battery level (left)"), let value = extractPercentage(from: line) {
                    left = value
                } else if lower.contains("right battery level") || lower.contains("battery level (right)"), let value = extractPercentage(from: line) {
                    right = value
                } else if lower.contains("case battery level") || lower.contains("battery level (case)"), let value = extractPercentage(from: line) {
                    chargingCase = value
                } else if lower.contains("battery level") && left == nil && right == nil, let value = extractPercentage(from: line) {
                    // Catch-all if it doesn't specify left/right
                    left = value
                    right = value
                }

                if left != nil || right != nil {
                    // Do not stop until the right/case lines have had a chance to be read.
                }
            }

            return (left, right, chargingCase)
        } catch {
            return (nil, nil, nil)
        }
    }

    private func extractPercentage(from string: String) -> Int? {
        let parts = string.components(separatedBy: ":")
        guard let last = parts.last else { return nil }
        let digits = last.filter { $0.isNumber }
        guard let value = Int(digits), value >= 0, value <= 100 else { return nil }
        return value
    }

    // MARK: - IOKit fallback

    private func fetchBatteryFromIOKit() -> (left: Int?, right: Int?, case: Int?) {
        var iterator = io_iterator_t()
        let matchingDict = IOServiceMatching("AppleDeviceManagementHIDEventService")

        guard IOServiceGetMatchingServices(kIOMainPortDefault, matchingDict, &iterator) == KERN_SUCCESS else {
            return (nil, nil, nil)
        }

        defer { IOObjectRelease(iterator) }

        var left: Int?
        var right: Int?
        var chargingCase: Int?

        var object = IOIteratorNext(iterator)
        while object != 0 {
            defer {
                IOObjectRelease(object)
                object = IOIteratorNext(iterator)
            }

            let product = (IORegistryEntryCreateCFProperty(
                object,
                "Product" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() as? String ?? "").lowercased()

            guard isAirPodsName(product) else { continue }

            guard let property = IORegistryEntryCreateCFProperty(
                object,
                "BatteryPercent" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() else {
                continue
            }

            if let dictionary = property as? NSDictionary {
                left = left ?? batteryValue(in: dictionary, keys: ["BatteryPercentLeft", "Left"])
                right = right ?? batteryValue(in: dictionary, keys: ["BatteryPercentRight", "Right"])
                chargingCase = chargingCase ?? batteryValue(in: dictionary, keys: ["BatteryPercentCase", "Case"])
            } else if let number = property as? NSNumber {
                let value = number.intValue
                if value >= 0 && value <= 100 {
                    left = left ?? value
                    right = right ?? value
                }
            }
        }

        return (left, right, chargingCase)
    }

    private func batteryValue(in dictionary: NSDictionary, keys: [String]) -> Int? {
        for key in keys {
            if let number = dictionary[key] as? NSNumber {
                let value = number.intValue
                if value >= 0 && value <= 100 { return value }
            }
            if let string = dictionary[key] as? String,
               let value = Int(string),
               value >= 0,
               value <= 100 {
                return value
            }
        }
        return nil
    }
}

// MARK: - VolumeBarView

final class VolumeBarView: NSView {

    // MARK: - Public State

    var volume: CGFloat = 0 {
        didSet {
            let clamped = max(0, min(100, volume))

            if volume != clamped {
                volume = clamped
                return
            }

            needsDisplay = true
        }
    }

    var isMuted: Bool = false {
        didSet {
            needsDisplay = true
        }
    }

    var currentDevice: String = "Unknown"
    
    var batteryLevel: CGFloat? = nil {
        didSet {
            if let value = batteryLevel {
                let clamped = max(0, min(100, value))
                if value != clamped {
                    batteryLevel = clamped
                    return
                }
            }
            needsDisplay = true
            needsLayout = false
        }
    }

    // MARK: - Private Properties

    private var circleRadius: CGFloat = 0
    private var isDraggingKnob = false

    private var minDecibels: Float = -96.0
    private var maxDecibels: Float = 0.0

    private var isBuiltInOutputDevice = false
    
    private var systemDeviceListenerBlock: AudioObjectPropertyListenerBlock?
    private var volumeListenerBlock: AudioObjectPropertyListenerBlock?
    private var currentListeningDevice: AudioDeviceID = kAudioObjectUnknown

    // MARK: - Initialization

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        wantsLayer = true

        // Establish the output-device state first, then start battery monitoring.
        // This avoids a startup race where the first battery callback arrives
        // before isBuiltInOutputDevice has been determined.
        refreshSystemAudioState()
        setupListeners()
        setupBatteryMonitoring()
    }
    
    private func setupBatteryMonitoring() {
        AirPodsBatteryMonitor.shared.onBatteryUpdate = { [weak self] newBattery in
            guard let self = self else { return }

            DispatchQueue.main.async {
                // The current output device determines whether the knob should
                // display the AirPods battery. The battery monitor itself only
                // reports the connected AirPods battery.
                
                // Debugging print statement to check logic flow
                #if DEBUG
                print("--- Battery Update ---")
                print("Received New Battery: \(String(describing: newBattery))")
                print("isBuiltInOutputDevice: \(self.isBuiltInOutputDevice)")
                #endif

                if self.isBuiltInOutputDevice {
                    self.batteryLevel = nil
                } else {
                    self.batteryLevel = newBattery
                }
                self.needsDisplay = true
            }
        }

        AirPodsBatteryMonitor.shared.startMonitoring()
    }
    
    deinit {
        removeVolumeListener()
        AirPodsBatteryMonitor.shared.stopMonitoring()
        
        if let block = systemDeviceListenerBlock {
            var deviceAddress = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &deviceAddress,
                DispatchQueue.main,
                block
            )
        }
    }

    // MARK: - Audio Listeners

    private func setupListeners() {
        var deviceAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        systemDeviceListenerBlock = { [weak self] (_, _) in
            DispatchQueue.main.async {
                self?.refreshSystemAudioState()
                self?.updateVolumeListener()
            }
        }

        if let block = systemDeviceListenerBlock {
            AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &deviceAddress,
                DispatchQueue.main,
                block
            )
        }

        updateVolumeListener()
    }

    private func updateVolumeListener() {
        let deviceID = getDefaultOutputDevice()
        
        removeVolumeListener()
        guard deviceID != kAudioObjectUnknown else { return }
        
        currentListeningDevice = deviceID
        volumeListenerBlock = { [weak self] (_, _) in
            DispatchQueue.main.async {
                self?.refreshSystemAudioState()
            }
        }

        guard let block = volumeListenerBlock else { return }

        let selectors: [AudioObjectPropertySelector] = [
            kAudioDevicePropertyVolumeScalar,
            kAudioDevicePropertyVolumeDecibels,
            kAudioDevicePropertyMute,
            kAudioHardwareServiceDeviceProperty_VirtualMainVolume
        ]

        for selector in selectors {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementWildcard
            )
            AudioObjectAddPropertyListenerBlock(deviceID, &address, DispatchQueue.main, block)
        }
    }

    private func removeVolumeListener() {
        guard currentListeningDevice != kAudioObjectUnknown, let block = volumeListenerBlock else { return }
        
        let selectors: [AudioObjectPropertySelector] = [
            kAudioDevicePropertyVolumeScalar,
            kAudioDevicePropertyVolumeDecibels,
            kAudioDevicePropertyMute,
            kAudioHardwareServiceDeviceProperty_VirtualMainVolume
        ]
        
        for selector in selectors {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementWildcard
            )
            AudioObjectRemovePropertyListenerBlock(currentListeningDevice, &address, DispatchQueue.main, block)
        }
        
        currentListeningDevice = kAudioObjectUnknown
    }

    // MARK: - Audio Device

    private func getDefaultOutputDevice() -> AudioDeviceID {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )

        guard status == noErr else {
            return kAudioObjectUnknown
        }

        return deviceID
    }

    private func refreshSystemAudioState() {
        let deviceID = getDefaultOutputDevice()

        guard deviceID != kAudioObjectUnknown else {
            volume = 0
            isMuted = false
            isBuiltInOutputDevice = false
            batteryLevel = nil
            return
        }

        updateOutputDeviceType(deviceID: deviceID)
        updateVolumeRange(deviceID: deviceID)

        let currentVolume = getSystemVolume(deviceID: deviceID)
        volume = CGFloat(currentVolume)

        isMuted = getSystemMuteState(deviceID: deviceID)
        
        // Battery is updated exclusively by AirPodsBatteryMonitor.
        // Do NOT read/write batteryLevel here: this method is called frequently
        // by CoreAudio volume callbacks and could overwrite a valid battery value.
        if isBuiltInOutputDevice {
            batteryLevel = nil
        }
    }

    private func updateOutputDeviceType(deviceID: AudioDeviceID) {
        var transportType = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &size,
            &transportType
        )

        guard status == noErr else {
            isBuiltInOutputDevice = false
            return
        }

        // Expanded check to ensure we only consider true built-in speakers as internal
        // Some software virtual devices might masquerade otherwise.
        isBuiltInOutputDevice = (transportType == kAudioDeviceTransportTypeBuiltIn)
    }

    private struct VolumeDecibelRange {
        let minimum: Float64
        let maximum: Float64
    }

    private func updateVolumeRange(deviceID: AudioDeviceID) {
        if let range = getVolumeDecibelRange(deviceID: deviceID, element: 1) {
            minDecibels = Float(range.minimum)
            maxDecibels = Float(range.maximum)
            return
        }

        if let range = getVolumeDecibelRange(deviceID: deviceID, element: 2) {
            minDecibels = Float(range.minimum)
            maxDecibels = Float(range.maximum)
            return
        }

        if let range = getVolumeDecibelRange(deviceID: deviceID, element: kAudioObjectPropertyElementMain) {
            minDecibels = Float(range.minimum)
            maxDecibels = Float(range.maximum)
            return
        }

        minDecibels = -96.0
        maxDecibels = 0.0
    }

    private func getVolumeDecibelRange(
        deviceID: AudioDeviceID,
        element: AudioObjectPropertyElement
    ) -> VolumeDecibelRange? {

        var range = AudioValueRange()
        var size = UInt32(MemoryLayout<AudioValueRange>.size)

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeRangeDecibels,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element
        )

        let status = AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &size,
            &range
        )

        guard status == noErr else { return nil }
        guard range.mMinimum < range.mMaximum else { return nil }

        return VolumeDecibelRange(minimum: range.mMinimum, maximum: range.mMaximum)
    }

    private func getSystemVolume(deviceID: AudioDeviceID) -> Float {
        if let virtual = getVirtualMainVolume(deviceID: deviceID) {
            return virtual * 100.0
        }

        if let scalar = getVolumeScalar(deviceID: deviceID, element: kAudioObjectPropertyElementMain) {
            return scalar * 100.0
        }

        if let left = getVolumeScalar(deviceID: deviceID, element: 1),
           let right = getVolumeScalar(deviceID: deviceID, element: 2) {
            return min(left, right) * 100.0
        }
        if let left = getVolumeScalar(deviceID: deviceID, element: 1) {
            return left * 100.0
        }
        if let right = getVolumeScalar(deviceID: deviceID, element: 2) {
            return right * 100.0
        }

        let leftDB = getVolumeDecibels(deviceID: deviceID, element: 1)
        let rightDB = getVolumeDecibels(deviceID: deviceID, element: 2)

        if let leftDB, let rightDB {
            return decibelsToUIVolume(min(leftDB, rightDB))
        }
        if let leftDB {
            return decibelsToUIVolume(leftDB)
        }
        if let rightDB {
            return decibelsToUIVolume(rightDB)
        }

        if let masterDB = getVolumeDecibels(deviceID: deviceID, element: kAudioObjectPropertyElementMain) {
            return decibelsToUIVolume(masterDB)
        }

        return 0
    }

    private func getVirtualMainVolume(deviceID: AudioDeviceID) -> Float? {
        var volume: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &size,
            &volume
        )

        guard status == noErr else { return nil }
        return max(0, min(1, volume))
    }

    private func setVirtualMainVolume(deviceID: AudioDeviceID, scalar: Float) -> Bool {
        var value = Float32(max(0, min(1, scalar)))
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )

        let size = UInt32(MemoryLayout<Float32>.size)

        let status = AudioObjectSetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            size,
            &value
        )

        return status == noErr
    }

    private func getVolumeDecibels(
        deviceID: AudioDeviceID,
        element: AudioObjectPropertyElement
    ) -> Float? {

        var volumeDB = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeDecibels,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element
        )

        let status = AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &size,
            &volumeDB
        )

        guard status == noErr else { return nil }
        return volumeDB
    }

    private func getVolumeScalar(
        deviceID: AudioDeviceID,
        element: AudioObjectPropertyElement
    ) -> Float? {

        var scalar = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element
        )

        let status = AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &size,
            &scalar
        )

        guard status == noErr else { return nil }
        return max(0, min(1, scalar))
    }

    private func setSystemVolume(uiVolume: Float) {
        let deviceID = getDefaultOutputDevice()
        guard deviceID != kAudioObjectUnknown else { return }

        let clampedVolume = max(0, min(100, uiVolume))

        if clampedVolume <= 0 {
            setSystemMute(deviceID: deviceID, muted: true)
            isMuted = true
            volume = 0
            return
        }

        if isMuted {
            setSystemMute(deviceID: deviceID, muted: false)
            isMuted = false
        }

        let scalar = clampedVolume / 100.0

        if setVirtualMainVolume(deviceID: deviceID, scalar: scalar) {
            return
        }

        if setVolumeScalar(deviceID: deviceID, element: kAudioObjectPropertyElementMain, scalar: scalar) {
            return
        }

        let leftOK = setVolumeScalar(deviceID: deviceID, element: 1, scalar: scalar)
        let rightOK = setVolumeScalar(deviceID: deviceID, element: 2, scalar: scalar)
        if leftOK || rightOK {
            return
        }

        updateVolumeRange(deviceID: deviceID)
        let decibels = uiVolumeToDecibels(clampedVolume)

        let leftDB = setVolumeDecibels(deviceID: deviceID, element: 1, decibels: decibels)
        let rightDB = setVolumeDecibels(deviceID: deviceID, element: 2, decibels: decibels)

        if leftDB && rightDB { return }

        _ = setVolumeDecibels(
            deviceID: deviceID,
            element: kAudioObjectPropertyElementMain,
            decibels: decibels
        )
    }

    private func setVolumeDecibels(
        deviceID: AudioDeviceID,
        element: AudioObjectPropertyElement,
        decibels: Float
    ) -> Bool {

        var volumeDB = Float32(decibels)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeDecibels,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element
        )

        let size = UInt32(MemoryLayout<Float32>.size)

        let status = AudioObjectSetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            size,
            &volumeDB
        )

        return status == noErr
    }

    private func setVolumeScalar(
        deviceID: AudioDeviceID,
        element: AudioObjectPropertyElement,
        scalar: Float
    ) -> Bool {

        var value = Float32(max(0, min(1, scalar)))
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element
        )

        let size = UInt32(MemoryLayout<Float32>.size)

        let status = AudioObjectSetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            size,
            &value
        )

        return status == noErr
    }

    private func uiVolumeToDecibels(_ volume: Float) -> Float {
        let normalized = max(0, min(1, volume / 100.0))
        return minDecibels + normalized * (maxDecibels - minDecibels)
    }

    private func decibelsToUIVolume(_ decibels: Float) -> Float {
        guard maxDecibels > minDecibels else { return 0 }

        if decibels <= minDecibels { return 0 }
        if decibels >= maxDecibels { return 100 }

        let normalized = (decibels - minDecibels) / (maxDecibels - minDecibels)
        return max(0, min(100, normalized * 100.0))
    }

    private func getSystemMuteState(deviceID: AudioDeviceID) -> Bool {
        if let masterMute = getMuteState(deviceID: deviceID, element: kAudioObjectPropertyElementMain) {
            return masterMute
        }
        if let leftMute = getMuteState(deviceID: deviceID, element: 1) {
            return leftMute
        }
        if let rightMute = getMuteState(deviceID: deviceID, element: 2) {
            return rightMute
        }
        return false
    }

    private func getMuteState(
        deviceID: AudioDeviceID,
        element: AudioObjectPropertyElement
    ) -> Bool? {

        var muted = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element
        )

        let status = AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &size,
            &muted
        )

        guard status == noErr else { return nil }
        return muted != 0
    }

    private func setSystemMute(deviceID: AudioDeviceID, muted: Bool) {
        if isBuiltInOutputDevice {
            if setMuteState(deviceID: deviceID, element: kAudioObjectPropertyElementMain, muted: muted) {
                return
            }
        }

        let leftSuccess = setMuteState(deviceID: deviceID, element: 1, muted: muted)
        let rightSuccess = setMuteState(deviceID: deviceID, element: 2, muted: muted)

        if leftSuccess || rightSuccess { return }

        _ = setMuteState(deviceID: deviceID, element: kAudioObjectPropertyElementMain, muted: muted)
    }

    private func setMuteState(
        deviceID: AudioDeviceID,
        element: AudioObjectPropertyElement,
        muted: Bool
    ) -> Bool {

        var muteValue = muted ? UInt32(1) : UInt32(0)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element
        )

        let size = UInt32(MemoryLayout<Float32>.size)

        let status = AudioObjectSetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            size,
            &muteValue
        )

        return status == noErr
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        updateVolume(at: point.x)
        isDraggingKnob = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDraggingKnob else { return }
        let point = convert(event.locationInWindow, from: nil)
        updateVolume(at: point.x)
    }

    override func mouseUp(with event: NSEvent) {
        isDraggingKnob = false
    }

    private func updateVolume(at x: CGFloat) {
        let width = bounds.width
        guard width > 0 else { return }

        let clampedX = max(0, min(width, x))
        let normalized = clampedX / width
        let newVolume = Float(normalized * 100.0)

        setSystemVolume(uiVolume: newVolume)
        volume = CGFloat(newVolume)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        let width = bounds.width
        let height = bounds.height
        guard width > 0, height > 0 else { return }

        circleRadius = height
        let radius = circleRadius / 2

        let circleCenterX = (volume / 100.0) * width
        let circleCenterXDisplay = max(radius, min(width - radius, circleCenterX))
        let circleCenterY = height / 2

        let fillWidth = max(circleRadius, min(width, circleCenterXDisplay + radius))

        let bgColor = isMuted
            ? NSColor(calibratedRed: 0.3, green: 0.3, blue: 0.3, alpha: 1.0)
            : NSColor(calibratedRed: 0.5, green: 0.5, blue: 0.5, alpha: 1.0)

        bgColor.setFill()
        let bgPath = NSBezierPath(
            roundedRect: NSRect(x: 0, y: 0, width: width, height: height),
            xRadius: radius,
            yRadius: radius
        )
        bgPath.fill()

        let fillColor = isMuted
            ? NSColor.white.withAlphaComponent(0.5)
            : NSColor.white.withAlphaComponent(0.8)

        fillColor.setFill()
        let fillPath = NSBezierPath(
            roundedRect: NSRect(x: 0, y: 0, width: fillWidth, height: height),
            xRadius: radius,
            yRadius: radius
        )
        fillPath.fill()

        NSGraphicsContext.current?.saveGraphicsState()

        let shadow = NSShadow()
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.shadowBlurRadius = 2
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.2)
        shadow.set()

        let thumbRect = NSRect(
            x: circleCenterXDisplay - radius,
            y: circleCenterY - radius,
            width: circleRadius,
            height: circleRadius
        )

        let circlePath = NSBezierPath(ovalIn: thumbRect)

        let gradientStart = (isMuted || volume == 0) ? NSColor.lightGray : NSColor.white.withAlphaComponent(0.8)
        let gradientEnd = (isMuted || volume == 0) ? NSColor.lightGray.withAlphaComponent(0.6) : NSColor.white.withAlphaComponent(0.6)

        if let gradient = NSGradient(starting: gradientStart, ending: gradientEnd) {
            gradient.draw(in: circlePath, relativeCenterPosition: .zero)
        }

        if let battery = batteryLevel, !isBuiltInOutputDevice, battery >= 0, battery <= 100 {
            NSGraphicsContext.current?.saveGraphicsState()

            // Giới hạn phần tô màu chỉ nằm gọn bên trong núm xoay (knob)
            circlePath.addClip()

            // Đổi màu fill theo mức pin
            let batteryFillColor: NSColor
            if battery < 20 {
                batteryFillColor = NSColor.systemRed.withAlphaComponent(0.92)
            } else if battery < 50 {
                batteryFillColor = NSColor.systemOrange.withAlphaComponent(0.92)
            } else {
                batteryFillColor = NSColor.systemGreen.withAlphaComponent(0.92)
            }

            batteryFillColor.setFill()

            // Tính chiều cao fill từ dưới lên trên theo % pin thực tế
            let fillHeight = max(0, min(circleRadius, circleRadius * (battery / 100.0)))
            let batteryRect = NSRect(
                x: thumbRect.minX,
                y: thumbRect.minY,
                width: thumbRect.width,
                height: fillHeight
            )
            NSBezierPath(rect: batteryRect).fill()

            NSGraphicsContext.current?.restoreGraphicsState()
            
            // ĐÃ XÓA: Đoạn code vẽ văn bản `percentText` hiển thị số % pin
        } else {
            drawSpeakerIcon(centerX: circleCenterXDisplay, centerY: circleCenterY)
        }

        let borderColor = NSColor.black.withAlphaComponent(0.3)
        borderColor.setStroke()
        circlePath.lineWidth = 0.5
        circlePath.stroke()

        NSGraphicsContext.current?.restoreGraphicsState()
    }

    private func drawSpeakerIcon(centerX: CGFloat, centerY: CGFloat) {
        guard let image = NSImage(named: "internal_speaker_icon") else { return }

        let imageSize = circleRadius * 0.8
        let imageRect = NSRect(
            x: centerX - imageSize / 2,
            y: centerY - imageSize / 2,
            width: imageSize,
            height: imageSize
        )

        image.draw(
            in: imageRect,
            from: NSRect(origin: .zero, size: image.size),
            operation: .sourceOver,
            fraction: 1.0
        )
    }
}
