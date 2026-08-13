import AppKit
import CoreAudio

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
    ///
    /// Built-in output nên dùng scalar để % khớp với
    /// volume mà macOS hiển thị.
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
        // Lắng nghe sự kiện thay đổi thiết bị mặc định (VD: cắm/rút tai nghe)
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

        // Lắng nghe âm lượng của thiết bị hiện tại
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

        // Các thuộc tính cần theo dõi: Mức % (Scalar), Mức dB, Trạng thái Mute
        let selectors: [AudioObjectPropertySelector] = [
            kAudioDevicePropertyVolumeScalar,
            kAudioDevicePropertyVolumeDecibels,
            kAudioDevicePropertyMute
        ]

        for selector in selectors {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementWildcard // Bắt cả Left, Right và Master
            )
            AudioObjectAddPropertyListenerBlock(deviceID, &address, DispatchQueue.main, block)
        }
    }

    private func removeVolumeListener() {
        guard currentListeningDevice != kAudioObjectUnknown, let block = volumeListenerBlock else { return }
        
        let selectors: [AudioObjectPropertySelector] = [
            kAudioDevicePropertyVolumeScalar,
            kAudioDevicePropertyVolumeDecibels,
            kAudioDevicePropertyMute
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

        var size = UInt32(
            MemoryLayout<AudioDeviceID>.size
        )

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

        updateOutputDeviceType(
            deviceID: deviceID
        )

        updateVolumeRange(
            deviceID: deviceID
        )

        let currentVolume = getSystemVolume(
            deviceID: deviceID
        )

        volume = CGFloat(currentVolume)

        isMuted = getSystemMuteState(
            deviceID: deviceID
        )
    }

    // MARK: - Output Device Type

    private func updateOutputDeviceType(
        deviceID: AudioDeviceID
    ) {
        var transportType = UInt32(0)

        var size = UInt32(
            MemoryLayout<UInt32>.size
        )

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

        isBuiltInOutputDevice =
            transportType == kAudioDeviceTransportTypeBuiltIn
    }

    // MARK: - Volume Range

    private struct VolumeDecibelRange {
        let minimum: Float64
        let maximum: Float64
    }

    private func updateVolumeRange(
        deviceID: AudioDeviceID
    ) {
        // Left
        if let range = getVolumeDecibelRange(
            deviceID: deviceID,
            element: 1
        ) {
            minDecibels = Float(range.minimum)
            maxDecibels = Float(range.maximum)
            return
        }

        // Right
        if let range = getVolumeDecibelRange(
            deviceID: deviceID,
            element: 2
        ) {
            minDecibels = Float(range.minimum)
            maxDecibels = Float(range.maximum)
            return
        }

        // Master
        if let range = getVolumeDecibelRange(
            deviceID: deviceID,
            element: kAudioObjectPropertyElementMain
        ) {
            minDecibels = Float(range.minimum)
            maxDecibels = Float(range.maximum)
            return
        }

        // Fallback
        minDecibels = -96.0
        maxDecibels = 0.0
    }

    private func getVolumeDecibelRange(
        deviceID: AudioDeviceID,
        element: AudioObjectPropertyElement
    ) -> VolumeDecibelRange? {

        var range = AudioValueRange()

        var size = UInt32(
            MemoryLayout<AudioValueRange>.size
        )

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

        guard status == noErr else {
            return nil
        }

        guard range.mMinimum < range.mMaximum else {
            return nil
        }

        return VolumeDecibelRange(
            minimum: range.mMinimum,
            maximum: range.mMaximum
        )
    }

    // MARK: - Read System Volume

    private func getSystemVolume(
        deviceID: AudioDeviceID
    ) -> Float {

        // =================================================
        // BUILT-IN MACBOOK SPEAKER
        // =================================================

        if isBuiltInOutputDevice {

            if let scalar = getVolumeScalar(
                deviceID: deviceID,
                element: kAudioObjectPropertyElementMain
            ) {
                return scalar * 100.0
            }

            if let scalar = getVolumeScalar(
                deviceID: deviceID,
                element: 1
            ) {
                return scalar * 100.0
            }
        }

        // =================================================
        // HEADPHONES / EXTERNAL OUTPUT
        // =================================================

        let leftDB = getVolumeDecibels(
            deviceID: deviceID,
            element: 1
        )

        let rightDB = getVolumeDecibels(
            deviceID: deviceID,
            element: 2
        )

        if let leftDB, let rightDB {
            let effectiveDB = min(
                leftDB,
                rightDB
            )

            return decibelsToUIVolume(
                effectiveDB
            )
        }

        if let leftDB {
            return decibelsToUIVolume(
                leftDB
            )
        }

        if let rightDB {
            return decibelsToUIVolume(
                rightDB
            )
        }

        // =================================================
        // MASTER dB
        // =================================================

        if let masterDB = getVolumeDecibels(
            deviceID: deviceID,
            element: kAudioObjectPropertyElementMain
        ) {
            return decibelsToUIVolume(
                masterDB
            )
        }

        // =================================================
        // FALLBACK SCALAR
        // =================================================

        if let scalar = getVolumeScalar(
            deviceID: deviceID,
            element: kAudioObjectPropertyElementMain
        ) {
            return scalar * 100.0
        }

        let leftScalar = getVolumeScalar(
            deviceID: deviceID,
            element: 1
        )

        let rightScalar = getVolumeScalar(
            deviceID: deviceID,
            element: 2
        )

        if let leftScalar, let rightScalar {
            return min(
                leftScalar,
                rightScalar
            ) * 100.0
        }

        if let leftScalar {
            return leftScalar * 100.0
        }

        if let rightScalar {
            return rightScalar * 100.0
        }

        return 0
    }

    // MARK: - Read dB

    private func getVolumeDecibels(
        deviceID: AudioDeviceID,
        element: AudioObjectPropertyElement
    ) -> Float? {

        var volumeDB = Float32(0)

        var size = UInt32(
            MemoryLayout<Float32>.size
        )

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

        guard status == noErr else {
            return nil
        }

        return volumeDB
    }

    // MARK: - Read Scalar

    private func getVolumeScalar(
        deviceID: AudioDeviceID,
        element: AudioObjectPropertyElement
    ) -> Float? {

        var scalar = Float32(0)

        var size = UInt32(
            MemoryLayout<Float32>.size
        )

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

        guard status == noErr else {
            return nil
        }

        return max(
            0,
            min(1, scalar)
        )
    }

    // MARK: - Set System Volume

    private func setSystemVolume(
        uiVolume: Float
    ) {

        let deviceID = getDefaultOutputDevice()

        guard deviceID != kAudioObjectUnknown else {
            return
        }

        let clampedVolume = max(
            0,
            min(100, uiVolume)
        )

        // =================================================
        // 0%
        // =================================================

        if clampedVolume <= 0 {

            setSystemMute(
                deviceID: deviceID,
                muted: true
            )

            isMuted = true
            volume = 0

            return
        }

        // =================================================
        // > 0% → UNMUTE
        // =================================================

        if isMuted {

            setSystemMute(
                deviceID: deviceID,
                muted: false
            )

            isMuted = false
        }

        // =================================================
        // BUILT-IN MACBOOK SPEAKER
        // =================================================

        if isBuiltInOutputDevice {

            let scalar =
                clampedVolume / 100.0

            // Master
            if setVolumeScalar(
                deviceID: deviceID,
                element: kAudioObjectPropertyElementMain,
                scalar: scalar
            ) {
                return
            }

            // Left
            if setVolumeScalar(
                deviceID: deviceID,
                element: 1,
                scalar: scalar
            ) {
                return
            }

            // Right
            _ = setVolumeScalar(
                deviceID: deviceID,
                element: 2,
                scalar: scalar
            )

            return
        }

        // =================================================
        // HEADPHONES / EXTERNAL OUTPUT
        // =================================================

        updateVolumeRange(
            deviceID: deviceID
        )

        let decibels =
            uiVolumeToDecibels(
                clampedVolume
            )

        // -------------------------------------------------
        // LEFT + RIGHT
        // -------------------------------------------------

        let leftSuccess =
            setVolumeDecibels(
                deviceID: deviceID,
                element: 1,
                decibels: decibels
            )

        let rightSuccess =
            setVolumeDecibels(
                deviceID: deviceID,
                element: 2,
                decibels: decibels
            )

        if leftSuccess && rightSuccess {
            return
        }

        // -------------------------------------------------
        // MASTER
        // -------------------------------------------------

        if setVolumeDecibels(
            deviceID: deviceID,
            element: kAudioObjectPropertyElementMain,
            decibels: decibels
        ) {
            return
        }

        // -------------------------------------------------
        // FALLBACK SCALAR
        // -------------------------------------------------

        let scalar =
            clampedVolume / 100.0

        let leftScalarSuccess =
            setVolumeScalar(
                deviceID: deviceID,
                element: 1,
                scalar: scalar
            )

        let rightScalarSuccess =
            setVolumeScalar(
                deviceID: deviceID,
                element: 2,
                scalar: scalar
            )

        if leftScalarSuccess || rightScalarSuccess {
            return
        }

        _ = setVolumeScalar(
            deviceID: deviceID,
            element: kAudioObjectPropertyElementMain,
            scalar: scalar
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

        let size = UInt32(
            MemoryLayout<Float32>.size
        )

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

        var value = Float32(
            max(
                0,
                min(1, scalar)
            )
        )

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element
        )

        let size = UInt32(
            MemoryLayout<Float32>.size
        )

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

    private func uiVolumeToDecibels(
        _ volume: Float
    ) -> Float {

        let normalized = max(
            0,
            min(
                1,
                volume / 100.0
            )
        )

        return minDecibels
            + normalized * (
                maxDecibels - minDecibels
            )
    }

    private func decibelsToUIVolume(
        _ decibels: Float
    ) -> Float {

        guard maxDecibels > minDecibels else {
            return 0
        }

        if decibels <= minDecibels {
            return 0
        }

        if decibels >= maxDecibels {
            return 100
        }

        let normalized =
            (decibels - minDecibels)
            / (maxDecibels - minDecibels)

        return max(
            0,
            min(
                100,
                normalized * 100.0
            )
        )
    }

    // MARK: - Mute

    private func getSystemMuteState(
        deviceID: AudioDeviceID
    ) -> Bool {

        if let masterMute = getMuteState(
            deviceID: deviceID,
            element: kAudioObjectPropertyElementMain
        ) {
            return masterMute
        }

        if let leftMute = getMuteState(
            deviceID: deviceID,
            element: 1
        ) {
            return leftMute
        }

        if let rightMute = getMuteState(
            deviceID: deviceID,
            element: 2
        ) {
            return rightMute
        }

        return false
    }

    private func getMuteState(
        deviceID: AudioDeviceID,
        element: AudioObjectPropertyElement
    ) -> Bool? {

        var muted = UInt32(0)

        var size = UInt32(
            MemoryLayout<UInt32>.size
        )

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

        guard status == noErr else {
            return nil
        }

        return muted != 0
    }

    private func setSystemMute(
        deviceID: AudioDeviceID,
        muted: Bool
    ) {

        if isBuiltInOutputDevice {

            if setMuteState(
                deviceID: deviceID,
                element: kAudioObjectPropertyElementMain,
                muted: muted
            ) {
                return
            }
        }

        let leftSuccess =
            setMuteState(
                deviceID: deviceID,
                element: 1,
                muted: muted
            )

        let rightSuccess =
            setMuteState(
                deviceID: deviceID,
                element: 2,
                muted: muted
            )

        if leftSuccess || rightSuccess {
            return
        }

        _ = setMuteState(
            deviceID: deviceID,
            element: kAudioObjectPropertyElementMain,
            muted: muted
        )
    }

    private func setMuteState(
        deviceID: AudioDeviceID,
        element: AudioObjectPropertyElement,
        muted: Bool
    ) -> Bool {

        var muteValue =
            muted
            ? UInt32(1)
            : UInt32(0)

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element
        )

        let size = UInt32(
            MemoryLayout<UInt32>.size
        )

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

    override func mouseDown(
        with event: NSEvent
    ) {

        let point = convert(
            event.locationInWindow,
            from: nil
        )

        updateVolume(
            at: point.x
        )

        isDraggingKnob = true
    }

    override func mouseDragged(
        with event: NSEvent
    ) {

        guard isDraggingKnob else {
            return
        }

        let point = convert(
            event.locationInWindow,
            from: nil
        )

        updateVolume(
            at: point.x
        )
    }

    override func mouseUp(
        with event: NSEvent
    ) {

        isDraggingKnob = false
    }

    // MARK: - Update Volume

    private func updateVolume(
        at x: CGFloat
    ) {

        let width = bounds.width

        guard width > 0 else {
            return
        }

        let clampedX = max(
            0,
            min(
                width,
                x
            )
        )

        let normalized =
            clampedX / width

        let newVolume = Float(
            normalized * 100.0
        )

        setSystemVolume(
            uiVolume: newVolume
        )

        volume = CGFloat(
            newVolume
        )
    }

    // MARK: - Drawing

    override func draw(
        _ dirtyRect: NSRect
    ) {

        super.draw(
            dirtyRect
        )

        let width = bounds.width
        let height = bounds.height

        guard width > 0, height > 0 else {
            return
        }

        circleRadius = height

        let radius =
            circleRadius / 2

        // -------------------------------------------------
        // Knob Position
        // -------------------------------------------------

        let circleCenterX =
            (volume / 100.0) * width

        let circleCenterXDisplay =
            max(
                radius,
                min(
                    width - radius,
                    circleCenterX
                )
            )

        let circleCenterY =
            height / 2

        let fillWidth =
            max(
                circleRadius,
                min(
                    width,
                    circleCenterXDisplay + radius
                )
            )

        // -------------------------------------------------
        // Background
        // -------------------------------------------------

        let bgColor = isMuted
            ? NSColor(
                calibratedRed: 0.3,
                green: 0.3,
                blue: 0.3,
                alpha: 1.0
            )
            : NSColor(
                calibratedRed: 0.5,
                green: 0.5,
                blue: 0.5,
                alpha: 1.0
            )

        bgColor.setFill()

        let bgPath = NSBezierPath(
            roundedRect: NSRect(
                x: 0,
                y: 0,
                width: width,
                height: height
            ),
            xRadius: radius,
            yRadius: radius
        )

        bgPath.fill()

        // -------------------------------------------------
        // Fill
        // -------------------------------------------------

        let fillColor = isMuted
            ? NSColor.white.withAlphaComponent(0.5)
            : NSColor.white.withAlphaComponent(0.8)

        fillColor.setFill()

        let fillPath = NSBezierPath(
            roundedRect: NSRect(
                x: 0,
                y: 0,
                width: fillWidth,
                height: height
            ),
            xRadius: radius,
            yRadius: radius
        )

        fillPath.fill()

        // -------------------------------------------------
        // Knob
        // -------------------------------------------------

        NSGraphicsContext.current?.saveGraphicsState()

        let shadow = NSShadow()

        shadow.shadowOffset =
            NSSize(
                width: 0,
                height: -1
            )

        shadow.shadowBlurRadius = 2

        shadow.shadowColor =
            NSColor.black.withAlphaComponent(0.2)

        shadow.set()

        let thumbRect = NSRect(
            x: circleCenterXDisplay - radius,
            y: circleCenterY - radius,
            width: circleRadius,
            height: circleRadius
        )

        let circlePath =
            NSBezierPath(
                ovalIn: thumbRect
            )

        // -------------------------------------------------
        // Gradient
        // -------------------------------------------------

        let gradientStart =
            (isMuted || volume == 0)
            ? NSColor.lightGray
            : NSColor.white.withAlphaComponent(0.8)

        let gradientEnd =
            (isMuted || volume == 0)
            ? NSColor.lightGray.withAlphaComponent(0.6)
            : NSColor.white.withAlphaComponent(0.6)

        if let gradient = NSGradient(
            starting: gradientStart,
            ending: gradientEnd
        ) {

            gradient.draw(
                in: circlePath,
                relativeCenterPosition: .zero
            )
        }

        // -------------------------------------------------
        // Battery
        // -------------------------------------------------

        if let battery = batteryLevel,
           battery > 0 {

            NSGraphicsContext.current?.saveGraphicsState()

            circlePath.addClip()

            let batteryFillColor =
                battery < 20
                ? NSColor.systemRed.withAlphaComponent(0.9)
                : NSColor.systemGreen.withAlphaComponent(0.9)

            batteryFillColor.setFill()

            let fillHeight =
                circleRadius * (
                    battery / 100.0
                )

            let batteryRect = NSRect(
                x: thumbRect.origin.x,
                y: thumbRect.origin.y,
                width: circleRadius,
                height: fillHeight
            )

            NSBezierPath(
                rect: batteryRect
            ).fill()

            NSGraphicsContext.current?.restoreGraphicsState()
        }

        // -------------------------------------------------
        // Border
        // -------------------------------------------------

        let borderColor =
            NSColor.black.withAlphaComponent(0.3)

        borderColor.setStroke()

        circlePath.lineWidth = 0.5

        circlePath.stroke()

        NSGraphicsContext.current?.restoreGraphicsState()

        // -------------------------------------------------
        // Speaker Icon
        // -------------------------------------------------

        drawSpeakerIcon(
            centerX: circleCenterXDisplay,
            centerY: circleCenterY
        )
    }

    // MARK: - Speaker Icon

    private func drawSpeakerIcon(
        centerX: CGFloat,
        centerY: CGFloat
    ) {

        guard let image = NSImage(
            named: "internal_speaker_icon"
        ) else {
            return
        }

        let imageSize =
            circleRadius * 0.8

        let imageRect = NSRect(
            x: centerX - imageSize / 2,
            y: centerY - imageSize / 2,
            width: imageSize,
            height: imageSize
        )

        image.draw(
            in: imageRect,
            from: NSRect(
                origin: .zero,
                size: image.size
            ),
            operation: .sourceOver,
            fraction: 1.0
        )
    }
}
