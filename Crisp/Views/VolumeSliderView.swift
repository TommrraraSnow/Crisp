import SwiftUI

/// DDC writes coalesce during a drag. CEC uses relative presses, so commit
/// only the final destination and dim the track until the TV confirms it.
struct VolumeSliderView: View {
    @ObservedObject var display: DisplayInfo
    @State private var localVolume: Double = 0
    @State private var isDragging: Bool = false

    var body: some View {
        HStack(spacing: 8) {
            BrightnessStepButton(systemName: "speaker.fill") { step(-volumeStep) }

            Slider(value: $localVolume, in: 0...100) { editing in
                isDragging = editing
                if editing {
                    VolumeService.shared.beginVolumeDrag(for: display)
                } else {
                    VolumeService.shared.setVolume(localVolume, for: display)
                }
            }
            // Same size as the brightness slider above it (docs/ui-notes.md).
            .controlSize(SystemLook.isMacOS27OrLater ? .regular : .small)
            .opacity(display.cecTarget == nil || isDragging ? 1 : 0.65)
            .accessibilityLabel("Speaker volume")
            .accessibilityValue("\(Int(localVolume))%")
            .onChange(of: localVolume) { _, newValue in
                // A CEC slider controls relative keys. Passing intermediate
                // positions during a reverse drag can keep turning the TV up.
                guard isDragging, !display.usesCECVolume else { return }
                VolumeService.shared.setVolume(newValue, for: display)
            }

            BrightnessStepButton(systemName: "speaker.wave.3.fill") { step(volumeStep) }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .task(id: display.displayID) { localVolume = display.sliderVolume }
        .onChange(of: display.sliderVolume) { _, newValue in
            // External change (volume keys, a probe adopting the OSD level).
            if !isDragging && abs(newValue - localVolume) >= 0.1 {
                if display.usesCECVolume {
                    withAnimation(.easeOut(duration: 0.18)) { localVolume = newValue }
                } else {
                    localVolume = newValue
                }
            }
        }
    }

    /// Volume change per tap of the speaker buttons, matching the volume keys' step.
    private var volumeStep: Double { 100.0 / 16.0 }

    private func step(_ delta: Double) {
        if display.usesCECVolume {
            VolumeService.shared.stepVolume(for: display, up: delta > 0, fine: false)
        } else {
            VolumeService.shared.setVolume(display.volume + delta, for: display)
        }
    }
}

/// The panel block that holds the combined volume slider, under combined brightness
/// and the Combined title.
struct CombinedVolumeBlock: View {
    let displays: [DisplayInfo]

    /// With Show Combined Volume and Show Volume Sliders on, and two or more speaker monitors.
    @MainActor
    static func isShown(_ displays: [DisplayInfo]) -> Bool {
        let settings = SettingsService.shared
        return settings.showCombinedVolume && settings.showVolumeSliders
            && displays.filter { !$0.isBuiltin && $0.volumeSupported }.count > 1
    }

    var body: some View {
        // No divider: it sits under the Combined title with combined brightness.
        CombinedVolumeSliderView(displays: displays.filter { !$0.isBuiltin })
            .padding(.bottom, 4)
    }
}

/// One speaker volume slider for every external with DDC volume, in its own panel block
/// under the combined brightness one. It sets them all to the same level.
struct CombinedVolumeSliderView: View {
    /// The externals; `speakers` filters on each use, since a volume probe can answer
    /// after the panel opens.
    let displays: [DisplayInfo]
    @State private var localVolume: Double = 0
    @State private var isDragging: Bool = false

    private var speakers: [DisplayInfo] { displays.filter(\.volumeSupported) }

    private var averageVolume: Double {
        let speakers = speakers
        guard !speakers.isEmpty else { return 0 }
        return speakers.map(\.sliderVolume).reduce(0, +) / Double(speakers.count)
    }

    var body: some View {
        HStack(spacing: 8) {
            BrightnessStepButton(systemName: "speaker.fill") { step(-volumeStep) }

            Slider(value: $localVolume, in: 0...100) { editing in
                isDragging = editing
                if editing {
                    for display in speakers { VolumeService.shared.beginVolumeDrag(for: display) }
                } else {
                    setAll(localVolume)
                }
            }
            .controlSize(SystemLook.isMacOS27OrLater ? .regular : .small)
            .accessibilityLabel("Combined speaker volume")
            .accessibilityValue("\(Int(localVolume))%")
            .onChange(of: localVolume) { _, newValue in
                guard isDragging else { return }
                setAll(newValue)
            }

            BrightnessStepButton(systemName: "speaker.wave.3.fill") { step(volumeStep) }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background {
            // Follows the displays' volume (keys, per-display sliders) while idle.
            ForEach(displays) { display in
                VolumeProbe(display: display) {
                    if !isDragging { localVolume = averageVolume }
                }
            }
        }
        .onAppear { localVolume = averageVolume }
    }

    /// Same step as the per-display buttons and the volume keys.
    private var volumeStep: Double { BrightnessKeySteps.step }

    private func step(_ delta: Double) {
        localVolume = max(0, min(100, averageVolume + delta))
        setAll(localVolume)
    }

    private func setAll(_ volume: Double) {
        for display in speakers where !isDragging || !display.usesCECVolume {
            VolumeService.shared.setVolume(volume, for: display)
        }
    }
}

/// Invisible observer of one display's volume, the counterpart of BrightnessProbe.
private struct VolumeProbe: View {
    @ObservedObject var display: DisplayInfo
    let onChange: () -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: display.sliderVolume) { _, _ in onChange() }
    }
}
