import AVFoundation
import HarnessCore
import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The same normalization path is used for PhotosPicker, imported images and camera captures.
/// ImageIO creates a bounded thumbnail without fully decoding a large HEIC into a UIImage.
enum ImageAttachmentPreparation {
    static let maximumSourceBytes = 64 * 1024 * 1024
    static let maximumPixelSize = 1600

    static func prepare(_ data: Data) throws -> Data {
        guard !data.isEmpty, data.count <= maximumSourceBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary),
              let context = CGContext(data: nil, width: thumbnail.width, height: thumbnail.height,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw AttachmentError.invalidImage("photo")
        }
        // JPEG has no alpha: flatten transparency on white instead of an implicit black background.
        let rect = CGRect(x: 0, y: 0, width: CGFloat(thumbnail.width), height: CGFloat(thumbnail.height))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(rect)
        context.draw(thumbnail, in: rect)
        guard let normalized = context.makeImage() else { throw AttachmentError.invalidImage("photo") }
        for quality in [0.85, 0.7, 0.55, 0.4, 0.25] {
            let output = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(destination, normalized, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            if CGImageDestinationFinalize(destination), output.length <= MessageAttachment.maximumBytes {
                return output as Data
            }
        }
        throw AttachmentError.tooLarge("photo")
    }

    @MainActor
    static func prepare(_ image: UIImage) throws -> Data {
        let width = image.size.width * image.scale
        let height = image.size.height * image.scale
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { throw AttachmentError.invalidImage("photo") }
        let ratio = min(1, CGFloat(maximumPixelSize) / max(width, height))
        let size = CGSize(width: max(1, floor(width * ratio)), height: max(1, floor(height * ratio)))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let normalized = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let data = normalized.jpegData(compressionQuality: 0.85) else { throw AttachmentError.invalidImage("photo") }
        return try prepare(data)
    }
}

/// Use from fileImporter; validates files before constructing the existing public attachment model.
enum DraftAttachmentImporter {
    static func load(from url: URL) throws -> MessageAttachment {
        let type = DraftAttachmentLoader.mediaType(for: url)
        let data = try DraftAttachmentLoader.readData(from: url)
        if type.hasPrefix("image/") {
            let jpeg = try ImageAttachmentPreparation.prepare(data)
            let name = url.deletingPathExtension().lastPathComponent + ".jpg"
            return try MessageAttachment(name: name, mediaType: "image/jpeg", data: jpeg)
        }
        return try MessageAttachment(name: url.lastPathComponent, mediaType: type, data: data)
    }
}

/// A reusable compact preview for composer drafts and already sent attachments.
struct AttachmentPreviewView: View {
    let attachment: MessageAttachment
    var onRemove: (() -> Void)? = nil

    private var previewImage: UIImage? {
        guard let source = CGImageSourceCreateWithData(attachment.data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 120
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: thumbnail)
    }

    var body: some View {
        HStack(spacing: 10) {
            if attachment.isImage, let image = previewImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
            } else {
                Image(systemName: "doc.text")
                    .font(.title2)
                    .frame(width: 48, height: 48)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(attachment.name).font(.caption.weight(.semibold)).lineLimit(1)
                Text(ByteCountFormatter.string(fromByteCount: Int64(attachment.data.count), countStyle: .file))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if let onRemove {
                Button(action: onRemove) { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Remove \(attachment.name)")
            }
        }
        .padding(8)
        .frame(maxWidth: 240, alignment: .leading)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
    }
}

/// Present in a sheet or fullScreenCover. The owner dismisses it in either callback.
/// Successful captures are orientation-normalized JPEGs, at most 1600 pixels on
/// their longest edge and at most 8 MiB. Camera access is requested only on display.
@MainActor
struct CameraCaptureView: View {
    let onCapture: (Data) -> Void
    let onCancel: () -> Void

    @Environment(\.openURL) private var openURL
    @State private var state: CameraState = .checking
    @State private var completed = false

    private enum CameraState {
        case checking
        case ready
        case unavailable(String, canOpenSettings: Bool)
    }

    var body: some View {
        Group {
            switch state {
            case .checking:
                NavigationStack {
                    ProgressView("Checking camera access…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .navigationTitle("Camera")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Cancel", action: cancel)
                            }
                        }
                }
            case .ready:
                CameraPickerController(
                    onCapture: capture,
                    onCancel: cancel,
                    onFailure: { message in
                        state = .unavailable(message, canOpenSettings: false)
                    }
                )
                .ignoresSafeArea()
            case .unavailable(let message, let canOpenSettings):
                NavigationStack {
                    ContentUnavailableView {
                        Label("Camera unavailable", systemImage: "camera")
                    } description: {
                        Text(message)
                    } actions: {
                        if canOpenSettings {
                            Button("Open Settings") {
                                if let url = URL(string: UIApplication.openSettingsURLString) {
                                    openURL(url)
                                }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        Button("Cancel", action: cancel)
                    }
                    .navigationTitle("Camera")
                    .navigationBarTitleDisplayMode(.inline)
                }
            }
        }
        .task { await prepareCamera() }
    }

    private func prepareCamera() async {
        guard UIImagePickerController.isSourceTypeAvailable(.camera),
              UIImagePickerController.availableMediaTypes(for: .camera)?.contains(UTType.image.identifier) == true else {
            state = .unavailable("This device does not have an available camera. Choose a photo or file instead.", canOpenSettings: false)
            return
        }
        // Protect against a missing generated usage description rather than asking
        // AVFoundation for access without the required Info.plist declaration.
        guard let usage = Bundle.main.object(forInfoDictionaryKey: "NSCameraUsageDescription") as? String,
              !usage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            state = .unavailable("Camera access is not configured in this build.", canOpenSettings: false)
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            state = .ready
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard !Task.isCancelled, !completed else { return }
            state = granted ? .ready : .unavailable("Camera access was denied. Allow camera access for Harness in Settings, then reopen the camera.", canOpenSettings: true)
        case .denied:
            state = .unavailable("Allow camera access for Harness in Settings, then reopen the camera.", canOpenSettings: true)
        case .restricted:
            state = .unavailable("Camera access is restricted on this device.", canOpenSettings: false)
        @unknown default:
            state = .unavailable("Camera access is currently unavailable.", canOpenSettings: false)
        }
    }

    private func capture(_ data: Data) {
        guard !completed else { return }
        completed = true
        onCapture(data)
    }

    private func cancel() {
        guard !completed else { return }
        completed = true
        onCancel()
    }
}

@MainActor
private struct CameraPickerController: UIViewControllerRepresentable {
    let onCapture: (Data) -> Void
    let onCancel: () -> Void
    let onFailure: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.delegate = context.coordinator
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier]
        picker.cameraCaptureMode = .photo
        picker.allowsEditing = false
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {
        context.coordinator.parent = self
    }

    static func dismantleUIViewController(_ picker: UIImagePickerController, coordinator: Coordinator) {
        picker.delegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        var parent: CameraPickerController
        private var completed = false

        init(parent: CameraPickerController) { self.parent = parent }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            guard !completed else { return }
            completed = true
            parent.onCancel()
        }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            guard !completed else { return }
            completed = true
            guard let image = info[.originalImage] as? UIImage,
                  let data = try? ImageAttachmentPreparation.prepare(image) else {
                parent.onFailure("The captured photo could not be prepared as a JPEG smaller than 8 MiB. Reopen the camera to try again.")
                return
            }
            parent.onCapture(data)
        }

    }
}
