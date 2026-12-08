import CoreLocation
import Foundation

@MainActor
final class LocationService: NSObject, ObservableObject {
    @Published var lastStatus: String = ""
    @Published var isLocating: Bool = false

    private let manager = CLLocationManager()
    private let geocoder = CLGeocoder()
    private var completion: ((Result<(lat: Double, lon: Double, countryCode: String), Error>) -> Void)?
    private var timeoutWorkItem: DispatchWorkItem?

    enum LocationError: LocalizedError {
        case denied
        case timeout
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .denied: return "定位权限未开启"
            case .timeout: return "定位超时"
            case .failed(let msg): return msg
            }
        }
    }

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyKilometer
    }

    func requestCurrentLocation(
        completion: @escaping (Result<(lat: Double, lon: Double, countryCode: String), Error>) -> Void
    ) {
        let auth = manager.authorizationStatus
        if auth == .denied || auth == .restricted {
            self.lastStatus = "系统定位权限未授权"
            completion(.failure(LocationError.denied))
            return
        }

        self.completion = completion
        self.isLocating = true
        self.lastStatus = "正在通过 CoreLocation 获取位置..."

        timeoutWorkItem?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.isLocating else { return }
            self.finish(with: .failure(LocationError.timeout))
        }
        timeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.0, execute: timeout)

        if auth == .notDetermined {
            manager.requestAlwaysAuthorization()
        }
        manager.startUpdatingLocation()
    }

    private func finish(with result: Result<(lat: Double, lon: Double, countryCode: String), Error>) {
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        manager.stopUpdatingLocation()
        isLocating = false
        let cb = completion
        completion = nil
        cb?(result)
    }
}

extension LocationService: CLLocationManagerDelegate {
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        let lat = loc.coordinate.latitude
        let lon = loc.coordinate.longitude

        Task { @MainActor in
            guard self.isLocating else { return }
            self.manager.stopUpdatingLocation()
            self.geocoder.reverseGeocodeLocation(loc) { [weak self] placemarks, _ in
                let country = placemarks?.first?.isoCountryCode ?? ""
                Task { @MainActor in
                    guard let self, self.isLocating else { return }
                    self.lastStatus = "CoreLocation 定位成功"
                    self.finish(with: .success((lat: lat, lon: lon, countryCode: country)))
                }
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let msg = error.localizedDescription
        let isDenied = (error as? CLError)?.code == .denied
        Task { @MainActor in
            guard self.isLocating else { return }
            if isDenied {
                self.lastStatus = "定位权限被拒绝"
                self.finish(with: .failure(LocationError.denied))
            } else {
                self.lastStatus = "定位失败：\(msg)"
                self.finish(with: .failure(LocationError.failed(msg)))
            }
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            if self.isLocating && (status == .authorized || status == .authorizedAlways) {
                self.manager.startUpdatingLocation()
            } else if self.isLocating && (status == .denied || status == .restricted) {
                self.lastStatus = "系统定位权限未授权"
                self.finish(with: .failure(LocationError.denied))
            }
        }
    }
}
