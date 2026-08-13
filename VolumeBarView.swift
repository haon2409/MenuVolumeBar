import AppKit
import CoreAudio
import AudioToolbox
import IOKit

// MARK: - Bluetooth Device Battery Monitor Service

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

    // MARK: - CoreAudio Device Helper

    func getCurrentOutputDeviceAddress() -> String? {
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

        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }

        var uidAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )

        var uidSize = UInt32(MemoryLayout<CFString?>.size)
        var deviceUID: CFString?

        let uidStatus = AudioObjectGetPropertyData(deviceID, &uidAddress, 0, nil, &uidSize, &deviceUID)
        
        guard uidStatus == noErr, let uid = deviceUID as String? else { return nil }

        let components = uid.components(separatedBy: ":")
        guard let rawAddress = components.first, rawAddress.contains("-") else {
            return nil
        }

        return rawAddress.replacingOccurrences(of: "-", with: ":").uppercased()
    }

    // MARK: - Battery Fetcher

    func fetchBatteryLevels(for macAddress: String? = nil) -> (left: Int?, right: Int?, case: Int?) {
        let address = macAddress ?? getCurrentOutputDeviceAddress()
        
        guard let targetAddress = address, !targetAddress.isEmpty else {
            return (nil, nil, nil)
        }

        return fetchBatteryFromSystemProfilerJSON(targetAddress: targetAddress)
    }

    private func fetchAndPublishBattery() {
        // Đẩy tác vụ gọi system_profiler xuống background thread để tránh block Main Thread
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let levels = self.fetchBatteryLevels()

            let effectiveBattery: CGFloat?
            if let left = levels.left, let right = levels.right {
                effectiveBattery = CGFloat(min(left, right))
            } else if let left = levels.left {
                effectiveBattery = CGFloat(left)
            } else if let right = levels.right {
                effectiveBattery = CGFloat(right)
            } else {
                effectiveBattery = nil
            }

            // Trả kết quả về Main Thread để cập nhật UI
            DispatchQueue.main.async {
                self.onBatteryUpdate?(effectiveBattery)
            }
        }
    }

    // MARK: - system_profiler JSON Parsing

    private func fetchBatteryFromSystemProfilerJSON(targetAddress: String) -> (left: Int?, right: Int?, case: Int?) {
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

            guard task.terminationStatus == 0,
                  let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                return (nil, nil, nil)
            }

            return findDeviceBatteryByAddress(targetAddress, in: root)
        } catch {
            return (nil, nil, nil)
        }
    }

    private func findDeviceBatteryByAddress(_ targetAddress: String, in root: [String: Any]) -> (left: Int?, right: Int?, case: Int?) {
        guard let bluetoothData = root["SPBluetoothDataType"] as? [[String: Any]] else {
            return (nil, nil, nil)
        }

        for controller in bluetoothData {
            let deviceLists = [
                controller["device_connected"] as? [[String: Any]],
                controller["device_not_connected"] as? [[String: Any]]
            ]

            for list in deviceLists.compactMap({ $0 }) {
                for deviceEntry in list {
                    for (_, rawDevice) in deviceEntry {
                        guard let device = rawDevice as? [String: Any],
                              let deviceAddress = device["device_address"] as? String,
                              deviceAddress.uppercased() == targetAddress
                        else {
                            continue
                        }

                        let left = percentage(from: device["device_batteryLevelLeft"]) ?? percentage(from: device["batteryLevelLeft"])
                        let right = percentage(from: device["device_batteryLevelRight"]) ?? percentage(from: device["batteryLevelRight"])
                        let chargingCase = percentage(from: device["device_batteryLevelCase"]) ?? percentage(from: device["batteryLevelCase"])
                        let mainBattery = percentage(from: device["device_batteryLevel"]) ?? percentage(from: device["batteryLevel"])

                        if left != nil || right != nil || chargingCase != nil {
                            return (left, right, chargingCase)
                        } else if let main = mainBattery {
                            return (main, main, nil)
                        }
                    }
                }
            }
        }

        return (nil, nil, nil)
    }

    private func percentage(from value: Any?) -> Int? {
        if let string = value as? String {
            let digits = string.filter { $0.isNumber }
            guard let number = Int(digits), number >= 0, number <= 100 else { return nil }
            return number
        }

        if let number = value as? NSNumber {
            let value = number.intValue
            return value >= 0 && value <= 100 ? value : nil
        }

        return nil
    }
}

// MARK: - VolumeBarView

final class VolumeBarView: NSView {

    // MARK: - Device Types for SF Symbols

    private enum AudioDeviceType {
        case builtInSpeaker
        case airPodsPro
        case airPods
        case headphones
        case speaker
        
        var systemIconName: String {
            switch self {
            case .builtInSpeaker: return "laptopcomputer"
            case .airPodsPro:     return "airpods.pro"
            case .airPods:        return "airpods.gen3"
            case .headphones:     return "headphones"
            case .speaker:        return "speaker.wave.2.fill"
            }
        }
    }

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

    var currentDevice: String = "Unknown" {
        didSet {
            updateDeviceType()
        }
    }
    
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
    private var currentDeviceType: AudioDeviceType = .builtInSpeaker
    
    private var systemDeviceListenerBlock: AudioObjectPropertyListenerBlock?
    private var volumeListenerBlock: AudioObjectPropertyListenerBlock?
    private var currentListeningDevice: AudioDeviceID = kAudioObjectUnknown

    private struct AudioOutputDevice {
        let id: AudioDeviceID
        let name: String
    }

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
        refreshSystemAudioState()
        setupListeners()
        setupBatteryMonitoring()
    }
    
    private func setupBatteryMonitoring() {
        AirPodsBatteryMonitor.shared.onBatteryUpdate = { [weak self] newBattery in
            guard let self = self else { return }

            DispatchQueue.main.async {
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
            currentDeviceType = .builtInSpeaker
            return
        }

        updateOutputDeviceType(deviceID: deviceID)
        updateVolumeRange(deviceID: deviceID)
        updateDeviceName(deviceID: deviceID)
        updateDeviceType()

        let currentVolume = getSystemVolume(deviceID: deviceID)
        volume = CGFloat(currentVolume)

        isMuted = getSystemMuteState(deviceID: deviceID)
        
        if isBuiltInOutputDevice {
            batteryLevel = nil
        }
    }

    private func updateDeviceName(deviceID: AudioDeviceID) {
        var name: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &name)
        if status == noErr {
            currentDevice = name as String
        }
    }

    private func updateDeviceType() {
        let lowerName = currentDevice.lowercased()
        
        if isBuiltInOutputDevice {
            currentDeviceType = .builtInSpeaker
        } else if lowerName.contains("airpods pro") {
            currentDeviceType = .airPodsPro
        } else if lowerName.contains("airpods max") {
            currentDeviceType = .headphones
        } else if lowerName.contains("airpods") || lowerName.contains("beats") {
            currentDeviceType = .airPods
        } else if lowerName.contains("speaker") || lowerName.contains("jbl") || lowerName.contains("marshall") {
            currentDeviceType = .speaker
        } else {
            currentDeviceType = .headphones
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

    // MARK: - Output Device Menu

    override func rightMouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)

        // Chỉ mở menu khi click vào knob, không phải bất kỳ vị trí nào trên thanh.
        guard isPointInsideKnob(point) else { return }

        showOutputDeviceMenu(event: event)
    }

    private func isPointInsideKnob(_ point: NSPoint) -> Bool {
        let radius = max(1, circleRadius / 2)
        let knobX = (volume / 100.0) * bounds.width
        let knobCenterX = max(radius, min(bounds.width - radius, knobX))
        let knobCenter = NSPoint(x: knobCenterX, y: bounds.height / 2)

        let dx = point.x - knobCenter.x
        let dy = point.y - knobCenter.y
        return (dx * dx + dy * dy) <= (radius * radius)
    }

    private func showOutputDeviceMenu(event: NSEvent) {
        let menu = NSMenu()

        let currentDeviceID = getDefaultOutputDevice()
        let devices = getAvailableOutputDevices()

        if devices.isEmpty {
            let item = NSMenuItem(
                title: "Không có đầu ra âm thanh",
                action: nil,
                keyEquivalent: ""
            )
            item.isEnabled = false
            menu.addItem(item)
        } else {
            for device in devices {
                let item = NSMenuItem(
                    title: device.name,
                    action: #selector(selectOutputDevice(_:)),
                    keyEquivalent: ""
                )

                item.target = self
                item.representedObject = NSNumber(value: device.id)

                if device.id == currentDeviceID {
                    item.state = .on
                }

                menu.addItem(item)
            }
        }

        menu.popUp(
            positioning: nil,
            at: event.locationInWindow,
            in: self
        )
    }

    private func getAvailableOutputDevices() -> [AudioOutputDevice] {
        var size: UInt32 = 0

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var status = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size
        )

        guard status == noErr, size >= UInt32(MemoryLayout<AudioDeviceID>.size) else {
            return []
        }

        let deviceCount = Int(size) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = Array(
            repeating: AudioDeviceID(0),
            count: deviceCount
        )

        status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceIDs
        )

        guard status == noErr else { return [] }

        return deviceIDs.compactMap { deviceID in
            guard deviceID != kAudioObjectUnknown,
                  deviceHasOutputStreams(deviceID: deviceID),
                  let name = getAudioDeviceName(deviceID: deviceID),
                  !name.isEmpty
            else {
                return nil
            }

            return AudioOutputDevice(id: deviceID, name: name)
        }
        .sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    private func deviceHasOutputStreams(deviceID: AudioDeviceID) -> Bool {
        var size: UInt32 = 0

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )

        var status = AudioObjectGetPropertyDataSize(
            deviceID,
            &address,
            0,
            nil,
            &size
        )

        guard status == noErr, size > 0 else { return false }

        let bufferListPointer = UnsafeMutablePointer<AudioBufferList>.allocate(
            capacity: Int(size)
        )
        defer {
            bufferListPointer.deallocate()
        }

        status = AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &size,
            bufferListPointer
        )

        guard status == noErr else { return false }

        let bufferList = bufferListPointer.pointee
        return bufferList.mNumberBuffers > 0
    }

    private func getAudioDeviceName(deviceID: AudioDeviceID) -> String? {
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = withUnsafeMutablePointer(to: &name) { pointer in
            AudioObjectGetPropertyData(
                deviceID,
                &address,
                0,
                nil,
                &size,
                pointer
            )
        }

        guard status == noErr, let unmanagedName = name else {
            return nil
        }

        return unmanagedName.takeUnretainedValue() as String
    }

    @objc private func selectOutputDevice(_ sender: NSMenuItem) {
        guard let number = sender.representedObject as? NSNumber else { return }

        let deviceID = AudioDeviceID(number.uint32Value)
        setDefaultOutputDevice(deviceID: deviceID)
    }

    private func setDefaultOutputDevice(deviceID: AudioDeviceID) {
        var mutableDeviceID = deviceID
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let size = UInt32(MemoryLayout<AudioDeviceID>.size)

        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            size,
            &mutableDeviceID
        )

        guard status == noErr else { return }

        // Cập nhật ngay UI và listener của volume theo thiết bị mới.
        refreshSystemAudioState()
        updateVolumeListener()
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

    // MARK: - Drawing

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

            circlePath.addClip()

            let batteryFillColor: NSColor
            if battery < 20 {
                batteryFillColor = NSColor.systemRed.withAlphaComponent(0.92)
            } else if battery < 50 {
                batteryFillColor = NSColor.systemOrange.withAlphaComponent(0.92)
            } else {
                batteryFillColor = NSColor.systemGreen.withAlphaComponent(0.92)
            }

            batteryFillColor.setFill()

            let fillHeight = max(0, min(circleRadius, circleRadius * (battery / 100.0)))
            let batteryRect = NSRect(
                x: thumbRect.minX,
                y: thumbRect.minY,
                width: thumbRect.width,
                height: fillHeight
            )
            NSBezierPath(rect: batteryRect).fill()

            NSGraphicsContext.current?.restoreGraphicsState()
        }

        drawDeviceIcon(centerX: circleCenterXDisplay, centerY: circleCenterY)

        let borderColor = NSColor.black.withAlphaComponent(0.3)
        borderColor.setStroke()
        circlePath.lineWidth = 0.5
        circlePath.stroke()

        NSGraphicsContext.current?.restoreGraphicsState()
    }

    private func drawDeviceIcon(centerX: CGFloat, centerY: CGFloat) {
        let iconName = currentDeviceType.systemIconName
        
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: circleRadius * 0.70, weight: .medium)
        guard let symbolImage = NSImage(systemSymbolName: iconName, accessibilityDescription: nil)?
                .withSymbolConfiguration(symbolConfig) else { return }

        let originalSize = symbolImage.size
        let maxDimension = circleRadius * 0.78
        let aspectRatio = originalSize.width / originalSize.height

        var targetWidth: CGFloat
        var targetHeight: CGFloat

        if aspectRatio > 1.0 {
            targetWidth = maxDimension
            targetHeight = maxDimension / aspectRatio
        } else {
            targetHeight = maxDimension
            targetWidth = maxDimension * aspectRatio
        }

        let imageRect = NSRect(
            x: centerX - targetWidth / 2,
            y: centerY - targetHeight / 2,
            width: targetWidth,
            height: targetHeight
        )

        let tintColor = (isMuted || volume == 0)
            ? NSColor.darkGray.withAlphaComponent(0.8)
            : NSColor.black.withAlphaComponent(0.75)

        NSGraphicsContext.current?.saveGraphicsState()
        
        // Sửa lỗi ép kiểu cứng (Force-cast)
        guard let tintedImage = symbolImage.copy() as? NSImage else {
            NSGraphicsContext.current?.restoreGraphicsState()
            return
        }
        
        tintedImage.lockFocus()
        tintColor.set()
        NSRect(origin: .zero, size: tintedImage.size).fill(using: .sourceAtop)
        tintedImage.unlockFocus()

        tintedImage.draw(
            in: imageRect,
            from: NSRect(origin: .zero, size: tintedImage.size),
            operation: .sourceOver,
            fraction: 1.0
        )

        NSGraphicsContext.current?.restoreGraphicsState()
    }
}
