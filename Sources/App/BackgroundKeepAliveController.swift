import AVFoundation
import Combine
import CoreLocation
import Foundation

enum BackgroundKeepAliveMode: String, CaseIterable, Identifiable {
    case off
    case silentAudio
    case impreciseLocation

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return "关闭"
        case .silentAudio: return "静音音频（混音）"
        case .impreciseLocation: return "非精确定位"
        }
    }

    var explanation: String {
        switch self {
        case .off:
            return "不申请音频或定位后台运行，只保留下载任务原有的限时后台任务。"
        case .silentAudio:
            return "循环播放本地静音 PCM，音频会话允许与其他 App 混音，不主动降低或打断其他声音。"
        case .impreciseLocation:
            return "仅在有活跃下载时请求约 3 千米精度的定位更新；可能显示定位指示并增加耗电。"
        }
    }
}

enum BackgroundKeepAliveStatus: Equatable {
    case off
    case waitingForDownloads
    case requestingPermission
    case running
    case interrupted
    case permissionDenied
    case restricted
    case unavailable
    case failed

    var title: String {
        switch self {
        case .off: return "已关闭"
        case .waitingForDownloads: return "等待活跃下载"
        case .requestingPermission: return "等待定位授权"
        case .running: return "正在运行"
        case .interrupted: return "音频已中断"
        case .permissionDenied: return "定位权限被拒绝"
        case .restricted: return "定位受系统限制"
        case .unavailable: return "当前不可用"
        case .failed: return "运行失败"
        }
    }
}

@MainActor
final class BackgroundKeepAliveController: NSObject, ObservableObject {
    static let shared = BackgroundKeepAliveController()

    private static let defaultsKey = "backgroundKeepAliveMode"

    @Published var mode: BackgroundKeepAliveMode {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: Self.defaultsKey)
            reconcile()
        }
    }
    @Published private(set) var status: BackgroundKeepAliveStatus = .off
    @Published private(set) var statusDetail = "后台辅助默认关闭。"

    private var activeDownloadCount = 0
    private var audioPlayer: AVAudioPlayer?
    private var audioSessionActive = false
    private var audioInterrupted = false
    private var locationRunning = false

    private lazy var locationManager: CLLocationManager = {
        let manager = CLLocationManager()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.distanceFilter = 250
        manager.pausesLocationUpdatesAutomatically = false
        return manager
    }()

    private override init() {
        let stored = UserDefaults.standard.string(forKey: Self.defaultsKey)
        mode = stored.flatMap(BackgroundKeepAliveMode.init(rawValue:)) ?? .off
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(handleAudioInterruption(_:)),
                           name: AVAudioSession.interruptionNotification, object: nil)
        center.addObserver(self, selector: #selector(handleAudioRouteChange(_:)),
                           name: AVAudioSession.routeChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(handleMediaServicesReset(_:)),
                           name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        reconcile()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// 主代理在 jobs 增删、开始、暂停、完成、失败或取消后同步调用；0 会立即释放资源。
    func synchronize(activeDownloadCount: Int) {
        self.activeDownloadCount = max(0, activeDownloadCount)
        reconcile()
    }

    /// 返回前台或打开设置页时刷新系统授权状态，并重试可恢复的音频会话。
    func refresh() {
        reconcile()
    }

    func retry() {
        stopAudio()
        stopLocation()
        audioInterrupted = false
        reconcile()
    }

    var canRetry: Bool {
        status == .failed || status == .interrupted || status == .unavailable
    }

    var needsLocationSettings: Bool {
        status == .permissionDenied || status == .restricted
    }

    private func reconcile() {
        guard activeDownloadCount > 0, mode != .off else {
            stopAudio()
            stopLocation()
            if mode == .off {
                status = .off
                statusDetail = "后台辅助已关闭。"
            } else {
                status = .waitingForDownloads
                statusDetail = "已记住选择；出现活跃下载时才启动，数量归零时停止。"
            }
            return
        }

        switch mode {
        case .off:
            break
        case .silentAudio:
            stopLocation()
            startAudioIfNeeded()
        case .impreciseLocation:
            stopAudio()
            startLocationIfNeeded()
        }
    }

    // MARK: - 静音 PCM

    private func startAudioIfNeeded() {
        guard !audioInterrupted else {
            status = .interrupted
            statusDetail = "等待系统结束音频中断；若没有自动恢复，可点“重试”。"
            return
        }
        if audioPlayer?.isPlaying == true {
            status = .running
            statusDetail = "本地静音 PCM 循环中；\(activeDownloadCount) 个活跃下载，允许其他 App 同时播放。"
            return
        }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true, options: [])
            audioSessionActive = true

            if audioPlayer == nil {
                audioPlayer = try AVAudioPlayer(contentsOf: try silentWAVURL())
                audioPlayer?.numberOfLoops = -1
                audioPlayer?.volume = 1 // PCM 样本本身全为 0，不用降低非静音流的音量。
                audioPlayer?.prepareToPlay()
            }
            guard audioPlayer?.play() == true else {
                throw BackgroundKeepAliveError.audioStartFailed
            }
            status = .running
            statusDetail = "本地静音 PCM 循环中；\(activeDownloadCount) 个活跃下载，允许其他 App 同时播放。"
        } catch {
            audioPlayer?.stop()
            audioPlayer = nil
            if audioSessionActive {
                try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
                audioSessionActive = false
            }
            status = .failed
            statusDetail = "静音音频无法运行：\(error.localizedDescription)"
        }
    }

    private func stopAudio() {
        audioPlayer?.stop()
        audioPlayer = nil
        if audioSessionActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
            audioSessionActive = false
        }
        audioInterrupted = false
    }

    private func silentWAVURL() throws -> URL {
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let url = directory.appendingPathComponent("m3u8grab-silent-8khz.wav")
        // 8 kHz / 单声道 / 16-bit PCM / 1 秒，RIFF 头 44 字节 + 16000 字节静音样本。
        if FileManager.default.fileExists(atPath: url.path),
           let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
           (attributes[.size] as? NSNumber)?.intValue == 16044 {
            return url
        }
        try Self.makeSilentWAV().write(to: url, options: .atomic)
        return url
    }

    private static func makeSilentWAV() -> Data {
        let sampleCount = 8_000
        let payloadSize = sampleCount * 2
        var data = Data()
        data.append(contentsOf: Array("RIFF".utf8))
        data.appendLittleEndian(UInt32(36 + payloadSize))
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        data.appendLittleEndian(UInt32(16)) // PCM fmt chunk
        data.appendLittleEndian(UInt16(1))  // linear PCM
        data.appendLittleEndian(UInt16(1))  // mono
        data.appendLittleEndian(UInt32(8_000))
        data.appendLittleEndian(UInt32(16_000))
        data.appendLittleEndian(UInt16(2))
        data.appendLittleEndian(UInt16(16))
        data.append(contentsOf: Array("data".utf8))
        data.appendLittleEndian(UInt32(payloadSize))
        data.append(Data(count: payloadSize))
        return data
    }

    @objc private func handleAudioInterruption(_ notification: Notification) {
        guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            audioInterrupted = true
            guard mode == .silentAudio, activeDownloadCount > 0 else { return }
            status = .interrupted
            statusDetail = "系统或其他音频会话中断了静音播放。"
        case .ended:
            audioInterrupted = false
            guard mode == .silentAudio, activeDownloadCount > 0 else { return }
            let rawOptions = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
            if options.contains(.shouldResume) {
                startAudioIfNeeded()
            } else {
                status = .interrupted
                statusDetail = "系统未建议自动恢复音频；可点“重试”，或改用非精确定位。"
            }
        @unknown default:
            audioInterrupted = false
            reconcile()
        }
    }

    @objc private func handleAudioRouteChange(_ notification: Notification) {
        guard mode == .silentAudio, activeDownloadCount > 0,
              audioPlayer?.isPlaying != true else { return }
        startAudioIfNeeded()
    }

    @objc private func handleMediaServicesReset(_ notification: Notification) {
        audioPlayer = nil
        audioSessionActive = false
        audioInterrupted = false
        if mode == .silentAudio { reconcile() }
    }

    // MARK: - 非精确定位

    private func startLocationIfNeeded() {
        guard CLLocationManager.locationServicesEnabled() else {
            stopLocation()
            status = .unavailable
            statusDetail = "系统定位服务已关闭。"
            return
        }

        switch locationManager.authorizationStatus {
        case .notDetermined:
            stopLocation()
            status = .requestingPermission
            statusDetail = "请允许“使用 App 期间”定位；不需要精确位置或始终访问权限。"
            locationManager.requestWhenInUseAuthorization()
        case .restricted:
            stopLocation()
            status = .restricted
            statusDetail = "设备管理、屏幕使用时间或系统策略限制了定位。"
        case .denied:
            stopLocation()
            status = .permissionDenied
            statusDetail = "定位权限被拒绝；后台辅助没有运行，可在系统设置中修改。"
        case .authorizedAlways, .authorizedWhenInUse:
            if !locationRunning {
                locationManager.allowsBackgroundLocationUpdates = true
                locationManager.showsBackgroundLocationIndicator = true
                locationManager.startUpdatingLocation()
                locationRunning = true
            }
            status = .running
            let accuracy = locationManager.accuracyAuthorization == .reducedAccuracy ? "系统非精确权限" : "约 3 千米精度"
            statusDetail = "\(accuracy)；\(activeDownloadCount) 个活跃下载，归零后停止定位。"
        @unknown default:
            stopLocation()
            status = .unavailable
            statusDetail = "无法识别当前定位授权状态。"
        }
    }

    private func stopLocation() {
        guard locationRunning else { return }
        locationManager.stopUpdatingLocation()
        locationManager.allowsBackgroundLocationUpdates = false
        locationManager.showsBackgroundLocationIndicator = false
        locationRunning = false
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            if self.mode == .impreciseLocation { self.reconcile() }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let nsError = error as NSError
        let code = CLError.Code(rawValue: nsError.code) ?? .locationUnknown
        let message = nsError.localizedDescription
        Task { @MainActor in
            guard self.mode == .impreciseLocation, self.activeDownloadCount > 0 else { return }
            if code == .denied {
                self.stopLocation()
                self.status = .permissionDenied
                self.statusDetail = "定位权限被收回，后台定位已停止。"
            } else if code == .locationUnknown {
                self.status = .running
                self.statusDetail = "暂时无法取得位置，系统定位服务会继续尝试。"
            } else {
                self.status = .failed
                self.statusDetail = "定位更新失败：\(message)"
            }
        }
    }

    private enum BackgroundKeepAliveError: LocalizedError {
        case audioStartFailed

        var errorDescription: String? {
            "系统音频播放器未能开始播放。"
        }
    }
}

extension BackgroundKeepAliveController: CLLocationManagerDelegate {}

private extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var littleEndian = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndian) { bytes in
            append(contentsOf: bytes)
        }
    }
}
