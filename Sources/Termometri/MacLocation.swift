// ABOUTME: The Mac's position, asked once through Core Location when the user presses "Usa la posizione del Mac"
// ABOUTME: Asks for permission the first time, gives up after a minute, and explains denials in Italian
import CoreLocation
import Foundation

@MainActor
final class MacLocation: NSObject, CLLocationManagerDelegate {
    enum Failure: Error, LocalizedError {
        case denied, unavailable, timedOut

        var errorDescription: String? {
            switch self {
            case .denied:
                return "consenti a Termometri la localizzazione in Impostazioni di Sistema › Privacy e sicurezza › Localizzazione, poi riprova."
            case .unavailable:
                return "il Mac non è riuscito a capire dove si trova. Controlla che Localizzazione sia attiva e riprova fra poco."
            case .timedOut:
                return "nessuna risposta entro un minuto. Riprova."
            }
        }
    }

    private let manager = CLLocationManager()
    private var continuation: CheckedContinuation<(latitude: Double, longitude: Double), Error>?
    private var requested = false

    /// One position, at about a kilometre's accuracy: the weather needs no more.
    func coordinate() async throws -> (latitude: Double, longitude: Double) {
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyKilometer
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            authorizationChanged()
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                self?.finish(.failure(Failure.timedOut))
            }
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated { authorizationChanged() }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let coordinate = locations.last?.coordinate
        MainActor.assumeIsolated {
            if let coordinate {
                finish(.success((coordinate.latitude, coordinate.longitude)))
            } else {
                finish(.failure(Failure.unavailable))
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let denied = (error as? CLError)?.code == .denied
        MainActor.assumeIsolated { finish(.failure(denied ? Failure.denied : Failure.unavailable)) }
    }

    /// Waits while the user has not answered the permission request; asks for the position once it is granted.
    private func authorizationChanged() {
        guard continuation != nil else { return }
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            finish(.failure(Failure.denied))
        default:
            guard !requested else { return }
            requested = true
            manager.requestLocation()
        }
    }

    private func finish(_ result: Result<(latitude: Double, longitude: Double), Error>) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(with: result)
    }
}
