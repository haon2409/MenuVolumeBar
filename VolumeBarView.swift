import AppKit
import CoreAudio
import AudioToolbox

final class VolumeBarView: NSView {

    // MARK: - Public State

    /// Giá trị volume hiển thị trên slider: 0...100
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
    var batteryLevel: CGFloat? = 85.0

    // MARK: - Private Properties

    private var circleRadius: CGFloat = 0
    private var isDraggingKnob = false

    /// Dải dB của output device hiện tại.
    private var minDecibels: Float = -96.0
    private var maxDecibels: Float = 0.0

    /// Loa tích hợp MacBook.
    private var isBuiltInOutputDevice = false
    
    /// Biến lưu trữ Listener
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
        refreshSystemAudioState()
        setupListeners()
    }
    
    deinit {
        removeVolumeListener()
        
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

    // MARK: - Refresh Audio State

    private func refreshSystemAudioState() {
        let deviceID = getDefaultOutputDevice()

        guard deviceID != kAudioObjectUnknown else {
            volume = 0
            isMuted = false
            isBuiltInOutputDevice = false
            return
        }

        updateOutputDeviceType(deviceID: deviceID)
        updateVolumeRange(deviceID: deviceID)

        let currentVolume = getSystemVolume(deviceID: deviceID)
        volume = CGFloat(currentVolume)

        isMuted = getSystemMuteState(deviceID: deviceID)
    }

    // MARK: - Output Device Type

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

        isBuiltInOutputDevice = transportType == kAudioDeviceTransportTypeBuiltIn
    }

    // MARK: - Volume Range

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

    // MARK: - Read System Volume (FIXED)

    private func getSystemVolume(deviceID: AudioDeviceID) -> Float {

        // 1. Ưu tiên Virtual Main Volume (ổn định nhất với AirPods / Bluetooth)
        if let virtual = getVirtualMainVolume(deviceID: deviceID) {
            return virtual * 100.0
        }

        // 2. Scalar Master
        if let scalar = getVolumeScalar(deviceID: deviceID, element: kAudioObjectPropertyElementMain) {
            return scalar * 100.0
        }

        // 3. Scalar Left / Right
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

        // 4. Fallback dB (chỉ khi Scalar không có)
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

    // MARK: - Virtual Main Volume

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

    // MARK: - Read dB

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

    // MARK: - Read Scalar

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

    // MARK: - Set System Volume (FIXED)

    private func setSystemVolume(uiVolume: Float) {

        let deviceID = getDefaultOutputDevice()
        guard deviceID != kAudioObjectUnknown else { return }

        let clampedVolume = max(0, min(100, uiVolume))

        // 0% → Mute
        if clampedVolume <= 0 {
            setSystemMute(deviceID: deviceID, muted: true)
            isMuted = true
            volume = 0
            return
        }

        // > 0% → Unmute
        if isMuted {
            setSystemMute(deviceID: deviceID, muted: false)
            isMuted = false
        }

        let scalar = clampedVolume / 100.0

        // 1. Virtual Main Volume (ưu tiên cao nhất)
        if setVirtualMainVolume(deviceID: deviceID, scalar: scalar) {
            return
        }

        // 2. Scalar Master
        if setVolumeScalar(deviceID: deviceID, element: kAudioObjectPropertyElementMain, scalar: scalar) {
            return
        }

        // 3. Scalar Left + Right
        let leftOK = setVolumeScalar(deviceID: deviceID, element: 1, scalar: scalar)
        let rightOK = setVolumeScalar(deviceID: deviceID, element: 2, scalar: scalar)
        if leftOK || rightOK {
            return
        }

        // 4. Fallback dB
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

    // MARK: - Write dB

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

    // MARK: - Write Scalar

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

    // MARK: - dB Conversion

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

    // MARK: - Mute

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

        let size = UInt32(MemoryLayout<UInt32>.size)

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

    // MARK: - Mouse Interaction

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

    // MARK: - Update Volume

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

        // Background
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

        // Fill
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

        // Knob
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

        // Battery
        if let battery = batteryLevel, battery > 0 {
            NSGraphicsContext.current?.saveGraphicsState()
            circlePath.addClip()

            let batteryFillColor = battery < 20
                ? NSColor.systemRed.withAlphaComponent(0.9)
                : NSColor.systemGreen.withAlphaComponent(0.9)

            batteryFillColor.setFill()

            let fillHeight = circleRadius * (battery / 100.0)
            let batteryRect = NSRect(
                x: thumbRect.origin.x,
                y: thumbRect.origin.y,
                width: circleRadius,
                height: fillHeight
            )
            NSBezierPath(rect: batteryRect).fill()

            NSGraphicsContext.current?.restoreGraphicsState()
        }

        // Border
        let borderColor = NSColor.black.withAlphaComponent(0.3)
        borderColor.setStroke()
        circlePath.lineWidth = 0.5
        circlePath.stroke()

        NSGraphicsContext.current?.restoreGraphicsState()

        // Speaker Icon
        drawSpeakerIcon(centerX: circleCenterXDisplay, centerY: circleCenterY)
    }

    // MARK: - Speaker Icon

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
