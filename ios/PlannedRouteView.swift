import MapboxMaps
import MapboxNavigationCore
import CoreLocation
import UIKit

final class PlannedFallbackLocationProvider {
    private let lock = NSLock()
    private var lastValidCourse: CLLocationDirection?
    private var latestLocation: MapboxMaps.Location?
    private var handlers: [UUID: ([MapboxMaps.Location]) -> Void] = [:]

    func update(with clLocation: CLLocation) {
        let location: MapboxMaps.Location
        let activeHandlers: [([MapboxMaps.Location]) -> Void]
        lock.lock()
        if clLocation.course >= 0 && clLocation.course.isFinite {
            lastValidCourse = clLocation.course
        }
        let resolvedBearing: CLLocationDirection? =
            (clLocation.course >= 0 && clLocation.course.isFinite) ? clLocation.course : lastValidCourse
        location = MapboxMaps.Location(
            coordinate: clLocation.coordinate,
            timestamp: clLocation.timestamp,
            altitude: clLocation.altitude,
            horizontalAccuracy: clLocation.horizontalAccuracy >= 0 ? clLocation.horizontalAccuracy : nil,
            verticalAccuracy: clLocation.verticalAccuracy >= 0 ? clLocation.verticalAccuracy : nil,
            speed: clLocation.speed >= 0 ? clLocation.speed : nil,
            speedAccuracy: clLocation.speedAccuracy >= 0 ? clLocation.speedAccuracy : nil,
            bearing: resolvedBearing,
            bearingAccuracy: clLocation.courseAccuracy >= 0 ? clLocation.courseAccuracy : nil
        )
        latestLocation = location
        activeHandlers = Array(handlers.values)
        lock.unlock()
        for handler in activeHandlers {
            handler([location])
        }
    }

    var signal: Signal<[MapboxMaps.Location]> {
        Signal { [weak self] handler in
            guard let self = self else { return AnyCancelable {} }
            let id = UUID()
            self.lock.lock()
            self.handlers[id] = handler
            let current = self.latestLocation
            self.lock.unlock()
            if let current = current {
                handler([current])
            }
            return AnyCancelable { [weak self] in
                self?.lock.lock()
                self?.handlers.removeValue(forKey: id)
                self?.lock.unlock()
            }
        }
    }

    func reset() {
        lock.lock()
        handlers.removeAll()
        latestLocation = nil
        lastValidCourse = nil
        lock.unlock()
    }
}

extension ExpoMapboxNavigationViewController {
    func setRouteMode(_ value: String?) {
        let wasPlanned = plannedMode
        plannedMode = value == "planned"
        if wasPlanned && !plannedMode {
            ExpoMapboxNavigationViewController.navigationProvider.routeVoiceController.speechSynthesizer.muted = requestedMute
            guidanceWasSuppressed = false
        }
        cameraController.configureViewport(planned: plannedMode, coordinates: plannedCoordinates)
        drawPlannedRoute()
        refreshPlannedInstructions()
        updateTripProgressVisibility()
        update()
    }
    func setReroutingEnabled(_ value: Bool?) { reroutingEnabled = value ?? true; update() }
    func setRouteDeviationTolerance(_ value: Double?) {
        let next = value.flatMap { $0.isFinite && $0 > 0 && $0 <= 50 ? $0 : nil } ?? 25
        if next != routeDeviationTolerance { plannedController.reset() }
        routeDeviationTolerance = next
        update()
    }
    func setRouteRevision(_ value: String?) {
        routeRevision = value ?? ""
        refreshPlannedInstructions()
        update()
    }
    func setPrefetchCoordinates(_ value: [CLLocationCoordinate2D]) { prefetchCoordinates = value; update() }
    func setFinalRouteChunk(_ value: Bool?) { finalRouteChunk = value ?? true; refreshPlannedInstructions() }
    func setGuidanceStatus(_ value: String?) { guidanceStatus = value ?? "preparing"; refreshPlannedInstructions() }
    func setIsOnPlannedRoute(_ value: Bool?) { isOnPlannedRoute = value; refreshPlannedInstructions() }
    func setGuidanceEnabled(_ value: Bool?) {
        guidanceEnabled = value ?? false
        refreshPlannedInstructions()
    }
    func setPlannedRouteCoordinates(_ coordinates: [CLLocationCoordinate2D]) {
        let unchanged = plannedCoordinates.count == coordinates.count && zip(plannedCoordinates, coordinates).allSatisfy { pair in pair.0.latitude == pair.1.latitude && pair.0.longitude == pair.1.longitude }
        if !unchanged {
            plannedController.reset()
            latestGuidanceProgress = nil
            installedGuidanceRoute = nil
            lastValidSpeedValue = nil
        }
        plannedCoordinates = coordinates
        cameraController.setCoordinates(coordinates)
        drawPlannedRoute()
        refreshPlannedInstructions()
    }
    func setPlannedRouteProgress(_ progress: [String: Double]?) {
        guard plannedMode, let progress = progress else { return }
        lastPlannedProgress = progress
        if plannedProgressLabel == nil {
            let label = UILabel()
            label.textAlignment = .center
            label.textColor = .darkGray
            label.backgroundColor = UIColor.white.withAlphaComponent(0.95)
            label.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                label.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                label.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
                label.heightAnchor.constraint(equalToConstant: 48)
            ])
            plannedProgressLabel = label
        }
        let distance = (progress["distanceRemaining"] ?? 0) / 1000
        let seconds = progress["durationRemaining"] ?? 0
        plannedProgressLabel?.text = seconds > 0 ? String(format: "%.1f km · %.0f min", locale: currentLocale, distance, seconds / 60) : String(format: "%.1f km", locale: currentLocale, distance)
        updateTripProgressVisibility()
        view.bringSubviewToFront(plannedProgressLabel!)
    }
    func drawPlannedRoute() {
        let coordinates = plannedMode
            ? (plannedCoordinates.count >= 2 ? plannedCoordinates : (currentCoordinates ?? []))
            : (currentCoordinates ?? [])
        if let map = navigationViewController?.navigationMapView?.mapView ?? plannedFallbackMap {
            plannedRenderer.draw(on: map, coordinates: coordinates, includeRouteLine: plannedMode)
        }
    }

    func resolvedMapStyleURI() -> StyleURI {
        currentMapStyle.flatMap(StyleURI.init(rawValue:)) ?? .streets
    }

    func preparePlannedMap() {
        guard plannedMode, navigationViewController == nil, plannedFallbackMap == nil else { return }
        let map = MapView(frame: view.bounds, mapInitOptions: MapInitOptions(styleURI: resolvedMapStyleURI()))
        map.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        var locationOptions = map.location.options
        locationOptions.puckType = .puck2D(.navigationDefault)
        locationOptions.puckBearing = .course
        locationOptions.puckBearingEnabled = true
        map.location.options = locationOptions
        if let currentMatching = navigation?.currentLocationMatching {
            plannedFallbackLocationProvider.update(with: currentMatching.enhancedLocation)
        }
        map.location.override(locationProvider: plannedFallbackLocationProvider.signal)
        view.insertSubview(map, at: 0)
        plannedFallbackMap = map
        plannedStyleSubscription = map.mapboxMap.onStyleLoaded.observe { [weak self] _ in
            guard let self = self else { return }
            try? map.mapboxMap.localizeLabels(into: self.currentLocale)
            self.drawPlannedRoute()
        }
        plannedPuckRenderSubscription = map.location.onPuckRender.observeNext { [weak self, weak map] _ in
            guard let self = self, let map = map else { return }
            self.plannedRenderer.ensurePuckAbovePlannedLayers(on: map)
        }
        cameraController.setLocale(currentLocale)
        cameraController.attachFallback(
            mapView: map,
            coordinates: plannedCoordinates,
            initialLocation: initialLocation,
            followingZoom: effectiveInitialFollowingZoom
        )
        tripSession?.startFreeDrive()
        refreshPlannedInstructions()
        drawPlannedRoute()
    }
    func applyRoutingPolicy() {
        let detectsReroute = reroutingEnabled && !plannedMode
        let alternativesEnabled = !(plannedMode || currentDisableAlternativeRoutes == true)
        let refreshPeriod: TimeInterval? = plannedMode ? nil : 120
        guard appliedRerouteDetects != detectsReroute
            || appliedAlternativesEnabled != alternativesEnabled
            || appliedRouteRefreshPeriod != refreshPeriod else {
            return
        }
        appliedRerouteDetects = detectsReroute
        appliedAlternativesEnabled = alternativesEnabled
        appliedRouteRefreshPeriod = refreshPeriod
        var config = ExpoMapboxNavigationViewController.navigationProvider.coreConfig
        config.routingConfig.rerouteConfig.detectsReroute = detectsReroute
        config.routingConfig.fasterRouteDetectionConfig = nil
        config.routingConfig.alternativeRoutesDetectionConfig = alternativesEnabled ? .init() : nil
        config.routingConfig.routeRefreshPeriod = refreshPeriod
        ExpoMapboxNavigationViewController.navigationProvider.apply(coreConfig: config)
    }
}
