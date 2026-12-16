//
//  PrivacyMonitor.swift
//  AI Camera
//
//  Watches two live facts other screens need: is there a network (and is it cellular), and has the
//  person allowed Location. The download sheet says "You're on cellular data right now" from the first;
//  Preferences says the place stamp is off when Location is off from the second.
//
//  ── History ──
//  This file used to drive the camera screen's privacy lock, an open or closed padlock that answered
//  "could anything about a shot leave the device right now?" on two axes: the look and the place. The
//  look's answer assumed Apple's eye might send a photo to Private Cloud Compute whenever there was a
//  network. That was wrong: Thomas asks only for `SystemLanguageModel` (Seeing.swift), which Apple's SDK
//  documents as "An on-device Apple Foundation Model"; Apple's cloud model is a separate class,
//  `PrivateCloudComputeLanguageModel`, that an app must ask for by name and that needs an entitlement
//  Thomas does not have (found by Hal 4's team and checked against the iOS 27.2 SDK, 2026-11-21; Mark
//  confirmed 2026-12-16). So every eye keeps the look on the device, the lock showed "may leave" when
//  nothing left, and the only thing that can leave is the place-name lookup, which the raw-coordinates
//  switch in Preferences already explains. Mark, 2026-12-16: remove the lock; its place on the camera
//  screen goes to the live eye. The name stays so the history reads straight. See HISTORY 2026-12-16.
//  The `NWPathMonitor` wrapper is shared in spirit with Hal.
//

import SwiftUI
import Network
import CoreLocation

// ==== LEGO START: 34 PrivacyMonitor (Network And Location, Watched) ====

/// Watches network reachability and the app's Location authorization. A single shared instance,
/// started at launch.
///
/// `@Observable` (not Combine) so SwiftUI tracks these the same way it tracks every other bit of app
/// state here.
@MainActor
@Observable
final class PrivacyMonitor: NSObject {
    static let shared = PrivacyMonitor()

    /// True when a usable network path exists (Wi-Fi, cellular, wired, or VPN). Until the first
    /// reading arrives this says "available", the cautious answer.
    var isNetworkAvailable: Bool { pathAvailable ?? true }
    private var pathAvailable: Bool?

    /// True when the network in use right now is cellular (no Wi-Fi or wired path), so a download would
    /// spend mobile data. The download sheet says so in one line (Mark, 2026-11-14: one line, no box).
    private(set) var isOnCellular = false

    /// True when the user has granted this app Location access. When false there is no coordinate at
    /// all, so the footer has no place stamp.
    private(set) var isLocationAuthorized: Bool = false

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.MarkFriedlander.AI-Camera.PrivacyMonitor")
    private var started = false

    /// Reads and observes Location authorization ONLY. It never requests permission and never starts
    /// location updates; `Place` (Camera.swift) owns all of that.
    private let locationAuth = CLLocationManager()

    private override init() {
        super.init()
        locationAuth.delegate = self
        isLocationAuthorized = Self.authorized(locationAuth.authorizationStatus)
    }

    /// Begin monitoring. Idempotent.
    func start() {
        guard !started else { return }
        started = true
        isLocationAuthorized = Self.authorized(locationAuth.authorizationStatus)
        monitor.pathUpdateHandler = { [weak self] path in
            // `.satisfied` means a usable path exists (VPN included). `.unsatisfied` and
            // `.requiresConnection` (Airplane Mode, Wi-Fi up but unreachable, cellular off) mean not.
            let available = (path.status == .satisfied)
            let cellular = available && path.usesInterfaceType(.cellular)
                && !path.usesInterfaceType(.wifi) && !path.usesInterfaceType(.wiredEthernet)
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.pathAvailable != available { self.pathAvailable = available }
                if self.isOnCellular != cellular { self.isOnCellular = cellular }
            }
        }
        monitor.start(queue: queue)
    }

    private static func authorized(_ status: CLAuthorizationStatus) -> Bool {
        status == .authorizedWhenInUse || status == .authorizedAlways
    }
}

extension PrivacyMonitor: @preconcurrency CLLocationManagerDelegate {
    /// Authorization changed: re-read it so Preferences updates the instant the user grants or revokes
    /// Location.
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        isLocationAuthorized = Self.authorized(manager.authorizationStatus)
    }
}

// ==== LEGO END: 34 PrivacyMonitor (Network And Location, Watched) ====
