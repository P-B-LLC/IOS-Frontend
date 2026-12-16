import AVFoundation
import PhotosUI
import SwiftUI
import UIKit

/// Apple's picker owns the grid. The app receives only the item the user taps.
struct PostMediaEntryView: View {
    @Binding var pickedMedia: PhotosPickerItem?
    let isOpeningCamera: Bool
    let message: String?
    let onCamera: () -> Void
    let onAttach: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var camera = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var mic = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var requestingMic = false

    private let theme = HomeTimeOfDay.current
    private var hasCamera: Bool { UIImagePickerController.isSourceTypeAvailable(.camera) }
    private var needsSettings: Bool {
        camera == .denied || camera == .restricted || (camera == .authorized && mic == .denied)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Camera roll")
                    .font(.community(.title2, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if hasCamera {
                    Button(action: onCamera) {
                        Label(isOpeningCamera ? "Opening camera…" : "Camera", systemImage: "camera.fill")
                            .font(.community(.subheadline, weight: .bold))
                            .padding(.horizontal, 16)
                            .frame(minHeight: 44)
                            .foregroundStyle(theme.onPrimaryAction)
                            .background(theme.primaryActionSurface, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isOpeningCamera)
                }
            }
            .padding(.horizontal, RepbaseDesign.pageInset)
            .padding(.vertical, 10)

            if let message {
                Text(message)
                    .font(.community(.footnote))
                    .foregroundStyle(theme.canvasSecondaryText)
                    .padding(.horizontal, RepbaseDesign.pageInset)
            }
            if hasCamera && needsSettings {
                Button(action: openSettings) {
                    Label("Camera & microphone settings", systemImage: "gearshape")
                        .frame(minHeight: 44)
                }
            } else if hasCamera && camera == .authorized && mic == .notDetermined {
                Button("Allow microphone for videos") {
                    requestingMic = true
                    Task {
                        mic = await AVCaptureDevice.requestAccess(for: .audio) ? .authorized : .denied
                        requestingMic = false
                    }
                }
                .disabled(requestingMic)
                .frame(minHeight: 44)
            }

            PhotosPicker(selection: $pickedMedia, matching: .any(of: [.images, .videos]),
                         preferredItemEncoding: .current) {
                Label("Choose from camera roll", systemImage: "photo.on.rectangle")
            }
            .photosPickerStyle(.inline)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("post.library")

            Text("Videos up to 30s · 15 MB · 1080p")
                .font(.community(.caption))
                .foregroundStyle(theme.secondaryText)
                .padding(.top, 8)

            Button(action: onAttach) {
                HStack(spacing: 12) {
                    Image(systemName: "link")
                        .foregroundStyle(theme.accent)
                        .frame(width: 32, height: 32)
                        .background(theme.accent.opacity(0.12), in: Circle())
                    Text("Share from your log")
                        .font(.community(.subheadline, weight: .bold))
                    Spacer()
                    Image(systemName: "chevron.forward")
                        .font(.community(.caption, weight: .bold))
                        .foregroundStyle(theme.secondaryText)
                }
                .padding(12)
                .background(theme.selectorSurface, in: RoundedRectangle(cornerRadius: 18))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, RepbaseDesign.pageInset)
            .padding(.vertical, 12)
        }
        .font(.community(.footnote, weight: .semibold))
        .onAppear(perform: refreshPermissions)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refreshPermissions() }
        }
        .onChange(of: isOpeningCamera) { refreshPermissions() }
    }

    private func refreshPermissions() {
        camera = AVCaptureDevice.authorizationStatus(for: .video)
        mic = AVCaptureDevice.authorizationStatus(for: .audio)
    }

    private func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}
