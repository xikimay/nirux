import SwiftUI
import VisionKit

/// The camera, reading QR codes until `read` takes one.
struct QRScanner: UIViewControllerRepresentable {
    let read: (String) -> Bool
    let failed: (Error) -> Void

    static var works: Bool { DataScannerViewController.isSupported && DataScannerViewController.isAvailable }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])], qualityLevel: .balanced, isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
        let coordinator = context.coordinator
        guard !scanner.isScanning, !coordinator.done, !coordinator.broken else { return }
        do {
            try scanner.startScanning()
        } catch {
            coordinator.broken = true
            // Why: SwiftUI is updating views here; the note `failed` shows waits for the next turn.
            Task { @MainActor in failed(error) }
        }
    }

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
    }

    func makeCoordinator() -> Coordinator { Coordinator(read: read) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let read: (String) -> Bool
        /// A code was taken: scanning doesn't start again.
        private(set) var done = false
        /// The camera didn't start: it isn't asked again with each update.
        var broken = false

        init(read: @escaping (String) -> Bool) { self.read = read }

        func dataScanner(_ scanner: DataScannerViewController, didAdd added: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let code) in added {
                guard let text = code.payloadStringValue, read(text) else { continue }
                done = true
                return scanner.stopScanning()
            }
        }
    }
}
