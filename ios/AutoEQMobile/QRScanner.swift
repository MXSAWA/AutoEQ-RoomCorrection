import AVFoundation
import SwiftUI
import UIKit

struct QRScanner: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    let onError: (String) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode, onError: onError) }
    func makeUIViewController(context: Context) -> PreviewController { PreviewController(coordinator: context.coordinator) }
    func updateUIViewController(_ vc: PreviewController, context: Context) { context.coordinator.onCode = onCode; context.coordinator.onError = onError }
    static func dismantleUIViewController(_ vc: PreviewController, coordinator: Coordinator) { coordinator.stop(permanent: true) }

    final class PreviewController: UIViewController {
        private weak var coordinator: Coordinator?
        private let preview: AVCaptureVideoPreviewLayer
        private let label = UILabel()
        init(coordinator: Coordinator) {
            self.coordinator = coordinator; preview = AVCaptureVideoPreviewLayer(session: coordinator.session)
            super.init(nibName: nil, bundle: nil); coordinator.controller = self
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
        override func viewDidLoad() {
            super.viewDidLoad(); view.backgroundColor = .black; view.accessibilityLabel = "二维码扫描预览"
            preview.videoGravity = .resizeAspectFill; view.layer.addSublayer(preview)
            label.textColor = .white; label.font = .preferredFont(forTextStyle: .callout)
            label.textAlignment = .center; label.numberOfLines = 0; label.isHidden = true; view.addSubview(label)
        }
        override func viewDidLayoutSubviews() { super.viewDidLayoutSubviews(); preview.frame = view.bounds; label.frame = view.bounds.insetBy(dx: 24, dy: 24); lockPortrait() }
        override func viewDidAppear(_ animated: Bool) { super.viewDidAppear(animated); coordinator?.start() }
        override func viewWillDisappear(_ animated: Bool) { super.viewWillDisappear(animated); coordinator?.stop(permanent: false) }
        func lockPortrait() { if let c = preview.connection, c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 } }
        func showStatus(_ text: String) { label.text = text; label.isHidden = false }
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        let session = AVCaptureSession()
        private let queue = DispatchQueue(label: "qr.scanner.session")
        var onCode: (String) -> Void
        var onError: (String) -> Void
        weak var controller: PreviewController?
        private var dismissed = false, delivered = false, requesting = false
        private var configured = false, active = false, finished = false
        init(onCode: @escaping (String) -> Void, onError: @escaping (String) -> Void) { self.onCode = onCode; self.onError = onError; super.init() }
        func start() {
            guard !dismissed, !delivered else { return }
            #if targetEnvironment(simulator)
            emit(error: "模拟器不支持相机，无法扫描二维码")
            #else
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized: queue.async { [weak self] in self?.runSession() }
            case .notDetermined:
                guard !requesting else { return }; requesting = true
                AVCaptureDevice.requestAccess(for: .video) { [weak self] ok in
                    DispatchQueue.main.async {
                        guard let self, !self.dismissed else { return }; self.requesting = false
                        guard ok else { self.deliver(error: "未获得相机权限，请在设置中开启"); return }
                        if self.controller?.viewIfLoaded?.window != nil { self.queue.async { [weak self] in self?.runSession() } }
                    }
                }
            case .denied: emit(error: "未获得相机权限，请在设置中开启")
            case .restricted: emit(error: "相机访问受限，无法扫描二维码")
            @unknown default: emit(error: "无法访问相机")
            }
            #endif
        }
        func stop(permanent: Bool) {
            if permanent { dismissed = true }
            let s = session; queue.async { [weak self] in self?.active = false; if permanent { self?.finished = true }; if s.isRunning { s.stopRunning() } }
        }
        private func runSession() {
            guard !finished else { return }; active = true
            if !configured { if let err = configure() { finished = true; active = false; emit(error: err); return }; configured = true }
            if !session.isRunning { session.startRunning() }
            DispatchQueue.main.async { [weak self] in guard let self, !self.dismissed else { return }; self.controller?.lockPortrait() }
        }
        private func configure() -> String? {
            session.beginConfiguration(); defer { session.commitConfiguration() }
            guard let dev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) ?? AVCaptureDevice.default(for: .video) else { return "未检测到可用摄像头" }
            guard let input = try? AVCaptureDeviceInput(device: dev), session.canAddInput(input) else { return "无法初始化相机" }
            session.addInput(input); let out = AVCaptureMetadataOutput()
            guard session.canAddOutput(out) else { return "无法配置二维码识别" }
            session.addOutput(out)
            guard out.availableMetadataObjectTypes.contains(.qr) else { return "当前设备不支持二维码识别" }
            out.setMetadataObjectsDelegate(self, queue: queue); out.metadataObjectTypes = [.qr]
            return nil
        }
        func metadataOutput(_ o: AVCaptureMetadataOutput, didOutput objs: [AVMetadataObject], from c: AVCaptureConnection) {
            guard active, !finished, let code = objs.compactMap({ $0 as? AVMetadataMachineReadableCodeObject }).first(where: { $0.type == .qr && !($0.stringValue ?? "").isEmpty })?.stringValue else { return }
            finished = true; active = false; if session.isRunning { session.stopRunning() }
            DispatchQueue.main.async { [weak self] in self?.deliver(code: code) }
        }
        private func emit(error: String) { DispatchQueue.main.async { [weak self] in self?.deliver(error: error) } }
        @MainActor private func deliver(code: String? = nil, error: String? = nil) {
            guard !dismissed, !delivered else { return }; delivered = true
            if let error { controller?.showStatus(error); onError(error) } else if let code { onCode(code) }
        }
    }
}
