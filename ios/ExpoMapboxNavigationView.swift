import ExpoModulesCore
import MapboxNavigationCore
import MapboxMaps
import MapboxNavigationUIKit
import MapboxDirections
import Combine

class ExpoMapboxNavigationView: ExpoView {
    private let onRouteProgressChanged = EventDispatcher()
    private let onSpeedLimitChanged = EventDispatcher()
    private let onCancelNavigation = EventDispatcher()
    private let onWaypointArrival = EventDispatcher()
    private let onFinalDestinationArrival = EventDispatcher()
    private let onRouteChanged = EventDispatcher()
    private let onUserOffRoute = EventDispatcher()
    private let onRoutesLoaded = EventDispatcher()
    private let onRouteFailedToLoad = EventDispatcher()
    private let onMarkerPress = EventDispatcher()
    private let onPlannedRouteLocation = EventDispatcher()

    let controller = ExpoMapboxNavigationViewController()

    required init(appContext: AppContext? = nil) {
        super.init(appContext: appContext)
        clipsToBounds = true
        addSubview(controller.view)

        // Use a closure that captures self weakly to dispatch events.
        // When this ExpoView is deallocated, the weak reference becomes nil
        // and the EventDispatcher's internal handler (which also holds
        // a [weak self] to the ExpoFabricView) won't be called at all,
        // preventing the "Cannot dispatch an event while the managing
        // ExpoFabricView is deallocated" warning.
        controller.onEvent = { [weak self] eventName, payload in
            guard let self = self else { return }
            switch eventName {
            case "onSpeedLimitChanged":
                self.onSpeedLimitChanged(payload)
            case "onRouteProgressChanged":
                self.onRouteProgressChanged(payload)
            case "onCancelNavigation":
                self.onCancelNavigation(payload)
            case "onWaypointArrival":
                self.onWaypointArrival(payload)
            case "onFinalDestinationArrival":
                self.onFinalDestinationArrival(payload)
            case "onRouteChanged":
                self.onRouteChanged(payload)
            case "onUserOffRoute":
                self.onUserOffRoute(payload)
            case "onRoutesLoaded":
                self.onRoutesLoaded(payload)
            case "onRouteFailedToLoad":
                self.onRouteFailedToLoad(payload)
            case "onPlannedRouteLocation":
                self.onPlannedRouteLocation(payload)
            case "onMarkerPress":
                self.onMarkerPress(payload)
            default:
                break
            }
        }
    }

    deinit { controller.stopPlannedRoute() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            Task { @MainActor [weak self] in
                self?.controller.resumeTripSessionIfNeeded()
            }
        }
    }

    override func layoutSubviews() {
        controller.view.frame = bounds
    }
}


class ExpoMapboxNavigationViewController: UIViewController {
    static let navigationProvider: MapboxNavigationProvider = MapboxNavigationProvider(coreConfig: CoreConfig(routingConfig: RoutingConfig(fasterRouteDetectionConfig: Optional<FasterRouteDetectionConfig>.none),locationSource: .live ))
    static weak var activeController: ExpoMapboxNavigationViewController?
    var mapboxNavigation: MapboxNavigation? = nil
    var routingProvider: RoutingProvider? = nil
    var navigation: NavigationController? = nil
    var tripSession: SessionController? = nil
    var navigationViewController: NavigationViewController? = nil

    let plannedRenderer = PlannedRouteRenderer()
    var plannedMode = false
    var reroutingEnabled = true
    var routeDeviationTolerance = 25.0
    var routeRevision = ""
    var guidanceEnabled = false
    var guidanceStatus = "preparing"
    var isOnPlannedRoute: Bool?
    let cameraController = NavigationCameraController()
    let cameraControlsView = NavigationCameraControlsView()
    var cameraControlsTopConstraint: NSLayoutConstraint?
    var hasAppliedInitialCamera = false
    var installedRouteRevision = ""
    var installedGuidanceRoute: Route?
    var installedNavigationRoutes: NavigationRoutes?
    var latestGuidanceProgress: RouteProgress?
    var currentRoadName: String?
    var lastKnownRoadName: String?
    let speedLimitIndicator = SpeedLimitIndicatorView()
    var speedLimitTopConstraint: NSLayoutConstraint?
    var finalRouteChunk = true
    var plannedCoordinates: [CLLocationCoordinate2D] = []
    var prefetchCoordinates: [CLLocationCoordinate2D] = []
    var requestedMute = false
    var guidanceWasSuppressed = true
    var plannedFallbackMap: MapView?
    let plannedFallbackLocationProvider = PlannedFallbackLocationProvider()
    var plannedFallbackBanner: InstructionsBannerView?
    var plannedProgressLabel: UILabel?
    var appliedRerouteDetects: Bool?
    var appliedAlternativesEnabled: Bool?
    var appliedRouteRefreshPeriod: TimeInterval?
    var locationMatchingSubscription: AnyCancellable?
    var bannerInstructionsCancellable: AnyCancellable?
    var plannedStyleSubscription: AnyCancelable?
    var plannedPuckRenderSubscription: AnyCancelable?
    lazy var plannedController = PlannedRouteController(
        provider: { [weak self] in self?.routingProvider },
        ready: { [weak self] routes, revision in
            guard let self = self, self.plannedMode, self.routeRevision == revision else { return }
            self.onRoutesCalculated(navigationRoutes: routes)
        },
        failed: { [weak self] message, revision in
            guard let self = self, self.plannedMode, self.routeRevision == revision else { return }
            self.onEvent?("onRouteFailedToLoad", ["errorMessage": message, "routeRevision": revision])
        })

    var currentCoordinates: Array<CLLocationCoordinate2D>? = nil
    var initialLocation: CLLocationCoordinate2D? = nil
    var initialLocationZoom: Double? = nil
    var currentWaypointIndices: Array<Int>? = nil
    var currentLocale: Locale = Locale.current
    var strings: NavigationStrings { NavigationStrings(locale: currentLocale) }
    var lastSpeedValue: Double?
    var lastValidSpeedValue: Double?
    var lastSpeedUnit = "km/h"
    var lastPlannedProgress: [String: Double]?
    var currentRouteProfile: String? = nil
    var currentRouteExcludeList: Array<String>? = nil
    var currentMapStyle: String? = nil
    var currentCustomRasterSourceUrl: String? = nil
    var currentPlaceCustomRasterLayerAbove: String? = nil
    var currentDisableAlternativeRoutes: Bool? = nil
    var currentFollowingZoom: Double? = nil
    var isUsingRouteMatchingApi: Bool = false
    var vehicleMaxHeight: Double? = nil
    var vehicleMaxWidth: Double? = nil
    var currentMarkers: Array<Dictionary<String, Any>>? = nil
    var pointAnnotationManager: PointAnnotationManager? = nil
    var _forceRecreateNavigationController: Bool = false
    var bottomLegendLabel: UILabel? = nil
    var showCancelButton: Bool = true
    var showTripProgress: Bool = true
    var showSpeedLimit: Bool = false
    var currentBottomLegend: String? = nil

    /// Callback for dispatching events back to the ExpoView.
    /// This closure captures the ExpoView weakly, so when the view is
    /// deallocated, calling this becomes a safe no-op and the
    /// EventDispatcher's internal handler (which holds a weak ref to the
    /// ExpoFabricView) is never invoked.
    var onEvent: ((String, [String: Any]) -> Void)?

    var calculateRoutesTask: Task<Void, Error>? = nil
    private var updateDebounceTimer: Timer? = nil
    private var routeProgressCancellable: AnyCancellable? = nil
    private var waypointArrivalCancellable: AnyCancellable? = nil
    private var reroutingCancellable: AnyCancellable? = nil
    private var sessionCancellable: AnyCancellable? = nil

    init() {
        super.init(nibName: nil, bundle: nil)
        NavigationLocalization.configure(currentLocale)
        mapboxNavigation = ExpoMapboxNavigationViewController.navigationProvider.mapboxNavigation
        routingProvider = mapboxNavigation!.routingProvider()
        navigation = mapboxNavigation!.navigation()
        tripSession = mapboxNavigation!.tripSession()
        locationMatchingSubscription = navigation!.locationMatching.sink { [weak self] state in
            guard let self = self else { return }
            let roadLabel = state.roadName?.text.trimmingCharacters(in: .whitespacesAndNewlines)
            self.currentRoadName = (roadLabel?.isEmpty == false) ? roadLabel : nil
            if let roadLabel = self.currentRoadName {
                self.lastKnownRoadName = roadLabel
            }
            self.updateSpeedLimit(state)
            if self.plannedMode { self.refreshPlannedInstructions() }
            guard self.plannedMode else { return }
            let coordinate = state.location.coordinate
            if self.plannedFallbackMap != nil {
                self.plannedFallbackLocationProvider.update(with: state.enhancedLocation)
            }
            self.onEvent?("onPlannedRouteLocation", ["latitude": coordinate.latitude, "longitude": coordinate.longitude])
            self.cameraController.updateFallbackLocation(state.enhancedLocation.coordinate, zoom: self.effectiveInitialFollowingZoom)
        }

        bannerInstructionsCancellable = navigation!.bannerInstructions.sink { [weak self] _ in
            guard let self = self, self.plannedMode else { return }
            DispatchQueue.main.async { [weak self] in
                self?.refreshPlannedInstructions()
            }
        }

        routeProgressCancellable = navigation!.routeProgress.sink { [weak self] progressState in
            guard let self = self else { return }
            if(progressState != nil){


                if !self.plannedMode {
                // For some reason the maneuver arrows sometimes (not consistently) show up the same color as the route line making them invisible.
                // This is a hack to always ensure the arrows are visible.
                try? self.navigationViewController?.navigationMapView?.mapView.mapboxMap.setLayerProperty(
                    for: "com.mapbox.navigation.arrow.next",
                    property: "line-color",
                    value: "#FFFFFF"
                )
                try? self.navigationViewController?.navigationMapView?.mapView.mapboxMap.setLayerProperty(
                    for: "com.mapbox.navigation.arrow.next.stroke",
                    property: "line-color",
                    value: "#FFFFFF"
                )
                try? self.navigationViewController?.navigationMapView?.mapView.mapboxMap.setLayerProperty(
                    for: "com.mapbox.navigation.arrow.next.symbol",
                    property: "icon-color",
                    value: "#FFFFFF"
                )
                try? self.navigationViewController?.navigationMapView?.mapView.mapboxMap.setLayerProperty(
                    for: "com.mapbox.navigation.arrow.next.symbol.casing",
                    property: "icon-color",
                    value: "#FFFFFF"
                )

                }
                if self.plannedMode {
                    if progressState?.routeProgress.route == self.installedGuidanceRoute {
                        self.latestGuidanceProgress = progressState?.routeProgress
                        if let step = progressState?.routeProgress.currentLegProgress.currentStep {
                            let stepRoad = step.codes?.first?.trimmingCharacters(in: .whitespacesAndNewlines)
                                ?? step.names?.first?.trimmingCharacters(in: .whitespacesAndNewlines)
                            if let stepRoad = stepRoad, !stepRoad.isEmpty {
                                self.lastKnownRoadName = stepRoad
                            }
                        }
                    }
                    if self.lastSpeedValue == nil {
                        let unit: UnitSpeed = self.lastSpeedUnit == "mph" ? .milesPerHour : .kilometersPerHour
                        if let annotatedSpeed = self.extractRouteAnnotatedSpeedLimit(unit: unit) {
                            self.lastSpeedValue = annotatedSpeed
                            self.lastValidSpeedValue = annotatedSpeed
                            self.refreshSpeedLimit()
                            self.emitSpeedLimitChanged(coordinate: self.navigation?.currentLocationMatching?.location.coordinate)
                        }
                    }
                    self.navigationViewController?.navigationMapView?.removeRoutes()
                    self.refreshPlannedInstructions()
                }
                self.drawPlannedRoute()
               self.onEvent?("onRouteProgressChanged", [
                    "distanceRemaining": progressState!.routeProgress.distanceRemaining,
                    "distanceTraveled": progressState!.routeProgress.distanceTraveled,
                    "durationRemaining": progressState!.routeProgress.durationRemaining,
                    "fractionTraveled": progressState!.routeProgress.fractionTraveled,
                ])
            }
        }

        waypointArrivalCancellable = navigation!.waypointsArrival.sink { [weak self] arrivalStatus in
            guard let self = self else { return }
            if self.plannedMode && (!self.finalRouteChunk || !self.guidanceEnabled) { return }
            let event = arrivalStatus.event
            if event is WaypointArrivalStatus.Events.ToFinalDestination {
                self.onEvent?("onFinalDestinationArrival", [:])
            } else if event is WaypointArrivalStatus.Events.ToWaypoint {
                self.onEvent?("onWaypointArrival", [:])
            }
        }

        reroutingCancellable = navigation!.rerouting.sink { [weak self] rerouteStatus in
            guard let self = self else { return }
            self.onEvent?("onRouteChanged", [:])
        }

        sessionCancellable = tripSession!.session.sink { [weak self] session in
            guard let self = self else { return }
            let state = session.state
            switch state {
                case .idle:
                    if self.viewIfLoaded?.window != nil && ExpoMapboxNavigationViewController.activeController === self {
                        Task { @MainActor [weak self] in
                            self?.resumeTripSessionIfNeeded()
                        }
                    }
                case .activeGuidance(let activeGuidanceState):
                    switch(activeGuidanceState){
                        case .offRoute:
                            self.onEvent?("onUserOffRoute", [:])
                        default: break
                    }
                default: break
            }
        }

    }

    @MainActor
    func resumeTripSessionIfNeeded() {
        guard viewIfLoaded?.window != nil else { return }
        ExpoMapboxNavigationViewController.activeController = self
        if let routes = installedNavigationRoutes {
            tripSession?.startActiveGuidance(with: routes, startLegIndex: 0)
        } else {
            tripSession?.startFreeDrive()
        }
    }

    func stopPlannedRoute() {
        hasAppliedInitialCamera = false
        cameraController.detach()
        plannedController.reset()
        locationMatchingSubscription?.cancel()
        bannerInstructionsCancellable?.cancel()
        plannedStyleSubscription?.cancel()
        plannedPuckRenderSubscription?.cancel()
        plannedPuckRenderSubscription = nil
        plannedFallbackLocationProvider.reset()
        calculateRoutesTask?.cancel()
        updateDebounceTimer?.invalidate()
        routeProgressCancellable?.cancel()
        waypointArrivalCancellable?.cancel()
        reroutingCancellable?.cancel()
        sessionCancellable?.cancel()
    }

    deinit {
        calculateRoutesTask?.cancel()
        updateDebounceTimer?.invalidate()
        routeProgressCancellable?.cancel()
        waypointArrivalCancellable?.cancel()
        reroutingCancellable?.cancel()
        sessionCancellable?.cancel()
        locationMatchingSubscription?.cancel()
        bannerInstructionsCancellable?.cancel()
        plannedPuckRenderSubscription?.cancel()
        plannedFallbackLocationProvider.reset()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        ExpoMapboxNavigationViewController.activeController = self
        installNavigationIndicators()
        Task { @MainActor [weak self] in self?.tripSession?.startFreeDrive() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        cameraController.updateFallbackLayout()
        positionCameraControls()
        positionSpeedLimitIndicator()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        ExpoMapboxNavigationViewController.activeController = self
        Task { @MainActor [weak self] in self?.resumeTripSessionIfNeeded() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        ExpoMapboxNavigationViewController.activeController = self
        Task { @MainActor [weak self] in self?.resumeTripSessionIfNeeded() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            if ExpoMapboxNavigationViewController.activeController === self && self.viewIfLoaded?.window == nil {
                ExpoMapboxNavigationViewController.activeController = nil
                self.tripSession?.setToIdle()
            } else if let active = ExpoMapboxNavigationViewController.activeController, active !== self {
                active.resumeTripSessionIfNeeded()
            }
        }
    }

    required init?(coder aDecoder: NSCoder) {
        super.init(coder: aDecoder)
        fatalError("This controller should not be loaded through a story board")
    }

    func isUS(lat: Double, lon: Double) -> Bool {
        if lat > 32.72 { return true }
        if lat < 25.83 { return false }
        let borderLat: Double
        if lon < -117.10 { borderLat = 32.53 }
        else if lon < -106.48 {
            borderLat = 32.53 + (31.76 - 32.53) * ((lon - -117.10) / (-106.48 - -117.10))
        }
        else if lon < -97.43 {
            borderLat = 31.76 + (25.89 - 31.76) * ((lon - -106.48) / (-97.43 - -106.48))
        }
        else { borderLat = 25.89 }
        return lat >= borderLat
    }

    func addCustomRasterLayer() {
        let navigationMapView = navigationViewController?.navigationMapView
        let sourceId = "raster-source"
        let layerId = "raster-layer"

        if(currentCustomRasterSourceUrl == nil){
            if let mapView = navigationMapView?.mapView.mapboxMap {
                if mapView.layerExists(withId: layerId) {
                    try? mapView.removeLayer(withId: layerId)
                }
                if mapView.sourceExists(withId: sourceId) {
                    try? mapView.removeSource(withId: sourceId)
                }
            }
            return
        }

        let sourceUrl = currentCustomRasterSourceUrl!

        var rasterSource = RasterSource(id: sourceId)

        rasterSource.tiles = [sourceUrl]
        rasterSource.tileSize = 256

        let rasterLayer = RasterLayer(id: layerId, source: sourceId)


        if let mapView = navigationMapView?.mapView.mapboxMap {
            if mapView.layerExists(withId: layerId) {
                try? mapView.removeLayer(withId: layerId)
            }
            if mapView.sourceExists(withId: sourceId) {
                try? mapView.removeSource(withId: sourceId)
            }

            try? mapView.addSource(rasterSource)
            try? mapView.addLayer(rasterLayer, layerPosition: .above(currentPlaceCustomRasterLayerAbove ?? "water"))
        }
    }


    func setCoordinates(coordinates: Array<CLLocationCoordinate2D>) {
        currentCoordinates = coordinates
        drawPlannedRoute()
        update()
    }

    func setVehicleMaxHeight(maxHeight: Double?) {
        vehicleMaxHeight = maxHeight
        update()
    }

    func setVehicleMaxWidth(maxWidth: Double?) {
        vehicleMaxWidth = maxWidth
        update()
    }

    func setLocale(locale: String?) {
        let previousLocale = currentLocale.identifier
        currentLocale = navigationLocale(locale)
        NavigationLocalization.configure(currentLocale)
        cameraController.setLocale(currentLocale)
        if previousLocale != currentLocale.identifier {
            plannedController.reset()
            latestGuidanceProgress = nil
            _forceRecreateNavigationController = true
        }
        if let map = plannedFallbackMap { try? map.mapboxMap.localizeLabels(into: currentLocale) }
        refreshSpeedLimit()
        refreshPlannedInstructions()
        if let progress = lastPlannedProgress { setPlannedRouteProgress(progress) }
        update()
    }

    func setIsUsingRouteMatchingApi(useRouteMatchingApi: Bool?){
        isUsingRouteMatchingApi = useRouteMatchingApi ?? false
        update()
    }

    func setWaypointIndices(waypointIndices: Array<Int>?){
        currentWaypointIndices = waypointIndices
        update()
    }

    func setRouteProfile(profile: String?){
        currentRouteProfile = profile
        update()
    }

    func setRouteExcludeList(excludeList: Array<String>?){
        currentRouteExcludeList = excludeList
        update()
    }

    func setMapStyle(style: String?){
        if currentMapStyle != style {
            currentMapStyle = style
            if let fallbackMap = plannedFallbackMap {
                fallbackMap.mapboxMap.loadStyle(resolvedMapStyleURI()) { [weak self, weak fallbackMap] _ in
                    guard let self = self, let fallbackMap = fallbackMap else { return }
                    try? fallbackMap.mapboxMap.localizeLabels(into: self.currentLocale)
                    self.drawPlannedRoute()
                }
            }
        }
        update()
    }

    func setCustomRasterSourceUrl(url: String?){
        currentCustomRasterSourceUrl = url
        update()
    }

    func setPlaceCustomRasterLayerAbove(layerId: String?){
        currentPlaceCustomRasterLayerAbove = layerId
        update()
    }

    func setDisableAlternativeRoutes(disableAlternativeRoutes: Bool?){
        currentDisableAlternativeRoutes = disableAlternativeRoutes
        update()
    }

    var effectiveInitialFollowingZoom: Double {
        let requested = currentFollowingZoom ?? initialLocationZoom ?? NavigationCameraController.defaultFollowingMinZoom
        return max(requested, NavigationCameraController.defaultFollowingMinZoom)
    }

    func recenterMap(){
        cameraController.requestFollowing(
            fallbackCoordinate: navigation?.currentLocationMatching?.location.coordinate ?? initialLocation,
            zoom: effectiveInitialFollowingZoom
        )
    }

    func setIsMuted(isMuted: Bool?){
        if(isMuted != nil){
            requestedMute = isMuted!
            ExpoMapboxNavigationViewController.navigationProvider.routeVoiceController.speechSynthesizer.muted = isMuted!
            refreshPlannedInstructions()
        }
    }

    func setInitialLocation(location: CLLocationCoordinate2D, zoom: Double?){
        initialLocation = location
        initialLocationZoom = zoom
        cameraController.setFallbackInitialLocation(location, zoom: effectiveInitialFollowingZoom)
        guard !hasAppliedInitialCamera, cameraController.policy.mode == .following else { return }
        if let navigationMapView = navigationViewController?.navigationMapView {
            if navigationMapView.navigationCamera.currentCameraState == .idle {
                hasAppliedInitialCamera = true
                navigationMapView.mapView.mapboxMap.setCamera(to: CameraOptions(center: location, zoom: effectiveInitialFollowingZoom, pitch: CGFloat(NavigationCameraController.defaultFollowingPitch)))
            }
        }
    }

    func setFollowingZoom(followingZoom: Double?){
        currentFollowingZoom = followingZoom
        cameraController.setFollowingZoom(followingZoom)
    }

    func setMarkers(markers: Array<Dictionary<String, Any>>?) {
        currentMarkers = markers
        updateMarkers()
    }

    func setShowCancelButton(show: Bool?){
        showCancelButton = show ?? true
    }

    func updateMarkers() {
        guard let navigationMapView = navigationViewController?.navigationMapView else { return }

        // Create annotation manager if it doesn't exist
        if pointAnnotationManager == nil {
            pointAnnotationManager = navigationMapView.mapView.annotations.makePointAnnotationManager()
            // Set delegate for tap handling
            pointAnnotationManager?.delegate = self
        }

        // Clear existing annotations
        pointAnnotationManager?.annotations = []

        guard let markers = currentMarkers else { return }

        var annotations: [PointAnnotation] = []

        for (index, marker) in markers.enumerated() {
            guard let lat = marker["latitude"] as? Double,
                  let lon = marker["longitude"] as? Double else {
                continue
            }

            let coordinate = CLLocationCoordinate2D(latitude: lat, longitude: lon)
            var annotation = PointAnnotation(id: marker["id"] as? String ?? "marker-\(index)", coordinate: coordinate)

            // Store marker data in userInfo using JSON encoding
            if let jsonData = try? JSONSerialization.data(withJSONObject: marker),
               let jsonString = String(data: jsonData, encoding: .utf8) {
                annotation.userInfo = ["markerData": jsonString]
            }

            // Get marker color (default to red)
            let markerColor = parseColor(from: marker["color"] as? String) ?? .red

            // Set marker icon (círculo con letra: "P" Parada / "S" Stop según idioma)
            if let iconName = marker["iconName"] as? String, let image = UIImage(named: iconName) {
                annotation.image = .init(image: image, name: iconName)
            } else {
                let letter = (marker["markerLetter"] as? String).map { String($0.prefix(1)) } ?? strings.defaultMarkerLetter
                let stopImage = makeStopMarkerImage(color: markerColor, letter: letter, size: 56)
                if let img = stopImage {
                    let colorHex = markerColor.toHexString()
                    annotation.image = .init(image: img, name: "stop-\(letter)-\(colorHex)")
                }
            }

            annotation.iconSize = 1.0
            annotations.append(annotation)
        }

        pointAnnotationManager?.annotations = annotations
    }

    /// Genera imagen de marcador: círculo con borde blanco, relleno del color y letra centrada.
    /// La letra es "P" (Parada) en español o "S" (Stop) en inglés según markerLetter.
    func makeStopMarkerImage(color: UIColor, letter: String, size: CGFloat) -> UIImage? {
        let strokeWidth: CGFloat = 3
        let letterChar = letter.isEmpty ? strings.defaultMarkerLetter : String(letter.prefix(1))
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size))
        let image = renderer.image { ctx in
            let rect = CGRect(x: strokeWidth / 2, y: strokeWidth / 2, width: size - strokeWidth, height: size - strokeWidth)
            ctx.cgContext.setFillColor(color.cgColor)
            ctx.cgContext.fillEllipse(in: rect)
            ctx.cgContext.setStrokeColor(UIColor.white.cgColor)
            ctx.cgContext.setLineWidth(strokeWidth)
            ctx.cgContext.strokeEllipse(in: rect)
            let paragraphStyle = NSMutableParagraphStyle()
            paragraphStyle.alignment = .center
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.boldSystemFont(ofSize: size * 0.4),
                .foregroundColor: UIColor.white,
                .paragraphStyle: paragraphStyle
            ]
            let textSize = letterChar.size(withAttributes: attrs)
            let textRect = CGRect(x: (size - textSize.width) / 2, y: (size - textSize.height) / 2 - 1, width: textSize.width, height: textSize.height)
            letterChar.draw(in: textRect, withAttributes: attrs)
        }
        return image
    }

    // Helper function to parse color from string (hex or rgb format)
    func parseColor(from colorString: String?) -> UIColor? {
        guard let colorString = colorString else { return nil }

        // Handle hex format: #RRGGBB or #RGB
        if colorString.hasPrefix("#") {
            var hexString = colorString.dropFirst()
            if hexString.count == 3 {
                hexString = hexString.map { "\($0)\($0)" }.joined()[...]
            }
            if hexString.count == 6 {
                var rgbValue: UInt64 = 0
                Scanner(string: String(hexString)).scanHexInt64(&rgbValue)
                return UIColor(
                    red: CGFloat((rgbValue & 0xFF0000) >> 16) / 255.0,
                    green: CGFloat((rgbValue & 0x00FF00) >> 8) / 255.0,
                    blue: CGFloat(rgbValue & 0x0000FF) / 255.0,
                    alpha: 1.0
                )
            }
        }

        // Handle rgb format: rgb(R, G, B)
        if colorString.lowercased().hasPrefix("rgb(") {
            let values = colorString
                .replacingOccurrences(of: "rgb(", with: "")
                .replacingOccurrences(of: ")", with: "")
                .split(separator: ",")
                .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }

            if values.count == 3 {
                return UIColor(
                    red: CGFloat(values[0]) / 255.0,
                    green: CGFloat(values[1]) / 255.0,
                    blue: CGFloat(values[2]) / 255.0,
                    alpha: 1.0
                )
            }
        }

        return nil
    }

    func update(){
        // Debounce: React Native sends props one-by-one in rapid succession.
        // Wait 80 ms so all props settle before firing a single Mapbox API call.
        updateDebounceTimer?.invalidate()
        updateDebounceTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.performUpdate()
        }
    }

    func performUpdate(){
        calculateRoutesTask?.cancel()
        applyRoutingPolicy()
        preparePlannedMap()

        if(currentCoordinates != nil && currentCoordinates!.count >= 2){
            let waypoints = currentCoordinates!.enumerated().map {
                let index = $0
                let coordinate = $1
                var waypoint = Waypoint(coordinate: coordinate)
                waypoint.separatesLegs = currentWaypointIndices == nil ? true : currentWaypointIndices!.contains(index)
                return waypoint
            }

            drawPlannedRoute()
            if plannedMode {
                plannedController.activate(currentCoordinates!, next: prefetchCoordinates, revision: routeRevision, tolerance: routeDeviationTolerance, locale: currentLocale)
            } else if(isUsingRouteMatchingApi){
                calculateMapMatchingRoutes(waypoints: waypoints)
            } else {
                calculateRoutes(waypoints: waypoints)
            }
        }
    }

    private func getProfileIdentifier(from profile: String?, forMapMatching: Bool = false) -> ProfileIdentifier? {
        guard let profile = profile else { return nil }
        switch profile {
        case "driving", "mapbox/driving":
            return .automobile
        case "driving-traffic", "mapbox/driving-traffic":
            return forMapMatching ? .automobile : .automobileAvoidingTraffic
        case "walking", "mapbox/walking":
            return .walking
        case "cycling", "mapbox/cycling":
            return .cycling
        default:
            return ProfileIdentifier(rawValue: profile)
        }
    }

    func calculateRoutes(waypoints: Array<Waypoint>){
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "max_height", value: String(format: "%.1f", vehicleMaxHeight ?? 0.0)),
            URLQueryItem(name: "max_width", value: String(format: "%.1f", vehicleMaxWidth ?? 0.0))
        ]
        if let excludes = currentRouteExcludeList, !excludes.isEmpty {
            queryItems.append(URLQueryItem(name: "exclude", value: excludes.joined(separator: ",")))
        }

        let routeOptions = NavigationRouteOptions(
            waypoints: waypoints,
            profileIdentifier: getProfileIdentifier(from: currentRouteProfile),
            queryItems: queryItems,
            locale: currentLocale,
            distanceUnit: currentLocale.usesMetricSystem ? LengthFormatter.Unit.meter : LengthFormatter.Unit.mile
        )

        calculateRoutesTask = Task {
            let result = await self.routingProvider!.calculateRoutes(options: routeOptions).result
            guard !Task.isCancelled else { return }
            switch result {
            case .failure(let error):
                self.onEvent?("onRouteFailedToLoad", [
                    "errorMessage": error.localizedDescription
                ])
                print(error.localizedDescription)
            case .success(let navigationRoutes):
                self.onRoutesCalculated(navigationRoutes: navigationRoutes)
            }
        }
    }

    func calculateMapMatchingRoutes(waypoints: Array<Waypoint>){
        let matchProfile = getProfileIdentifier(from: currentRouteProfile, forMapMatching: true)

        var matchQueryItems: [URLQueryItem] = []
        if let excludes = currentRouteExcludeList, !excludes.isEmpty {
            matchQueryItems.append(URLQueryItem(name: "exclude", value: excludes.joined(separator: ",")))
        }

        let matchOptions = NavigationMatchOptions(
            waypoints: waypoints,
            profileIdentifier: matchProfile,
            queryItems: matchQueryItems.isEmpty ? nil : matchQueryItems,
            distanceUnit: currentLocale.usesMetricSystem ? LengthFormatter.Unit.meter : LengthFormatter.Unit.mile
        )
        matchOptions.locale = currentLocale


        calculateRoutesTask = Task {
            let result = await self.routingProvider!.calculateRoutes(options: matchOptions).result
            guard !Task.isCancelled else { return }
            switch result {
            case .failure(let error):
                print("Map matching failed: \(error.localizedDescription). Falling back to regular routing...")
                self.calculateRoutes(waypoints: waypoints)
            case .success(let navigationRoutes):
                self.onRoutesCalculated(navigationRoutes: navigationRoutes)
            }
        }
    }

    @objc func cancelButtonClicked(_ sender: AnyObject?) {
        onEvent?("onCancelNavigation", [:])
    }

    func convertRoute(route: Route) -> Any {
        return [
            "distance": route.distance,
            "expectedTravelTime": route.expectedTravelTime,
            "legs": route.legs.map { leg in
                return [
                    "source": leg.source != nil ? [
                        "latitude": leg.source!.coordinate.latitude,
                        "longitude": leg.source!.coordinate.longitude
                    ] : nil,
                    "destination": leg.destination != nil ? [
                        "latitude": leg.destination!.coordinate.latitude,
                        "longitude": leg.destination!.coordinate.longitude
                    ] : nil,
                    "steps": leg.steps.map { step in
                        return [
                            "shape": step.shape != nil ? [
                                "coordinates": step.shape!.coordinates.map { coordinate in
                                    return [
                                        "latitude": coordinate.latitude,
                                        "longitude": coordinate.longitude,
                                    ]
                                }
                            ] : nil
                        ]
                    }
                ]
            }
        ]
    }

    func onRoutesCalculated(navigationRoutes: NavigationRoutes){
        let previousCameraState = navigationViewController?.navigationMapView?.navigationCamera.currentCameraState
            ?? (plannedFallbackMap != nil ? cameraController.currentNavigationCameraState : nil)
        installedNavigationRoutes = navigationRoutes
        if plannedMode {
            installedRouteRevision = routeRevision
            installedGuidanceRoute = navigationRoutes.mainRoute.route
            if lastSpeedValue == nil {
                let unit: UnitSpeed = lastSpeedUnit == "mph" ? .milesPerHour : .kilometersPerHour
                if let annotatedSpeed = extractRouteAnnotatedSpeedLimit(unit: unit) {
                    lastSpeedValue = annotatedSpeed
                    lastValidSpeedValue = annotatedSpeed
                    refreshSpeedLimit()
                    emitSpeedLimitChanged(coordinate: navigation?.currentLocationMatching?.location.coordinate)
                }
            }
        }
        onEvent?("onRoutesLoaded", [
            "routeRevision": routeRevision,
            "routes": [
                "mainRoute": convertRoute(route: navigationRoutes.mainRoute.route),
                "alternativeRoutes": navigationRoutes.alternativeRoutes.map { convertRoute(route: $0.route) }
            ]
        ])

        let topBanner = TopBannerViewController()
        topBanner.instructionsBannerView.distanceFormatter.locale = currentLocale
        let bottomBanner = BottomBannerViewController()
        bottomBanner.distanceFormatter.locale = currentLocale
        bottomBanner.dateFormatter.locale = currentLocale
        bottomBanner.dateFormatter.setLocalizedDateFormatFromTemplate("jmm")

        let navigationOptions = NavigationOptions(
            mapboxNavigation: self.mapboxNavigation!,
            voiceController: ExpoMapboxNavigationViewController.navigationProvider.routeVoiceController,
            eventsManager: ExpoMapboxNavigationViewController.navigationProvider.eventsManager(),
            styles: [DayStyle()],
            topBanner: topBanner,
            bottomBanner: bottomBanner
        )

        let newNavigationControllerRequired = navigationViewController == nil || _forceRecreateNavigationController

        if(newNavigationControllerRequired){
            pointAnnotationManager = nil
            bottomLegendLabel = nil
            if let oldVC = navigationViewController {
                oldVC.willMove(toParent: nil)
                oldVC.view.removeFromSuperview()
                oldVC.removeFromParent()
            }
            navigationViewController = NavigationViewController(
                navigationRoutes: navigationRoutes,
                navigationOptions: navigationOptions
            )
            _forceRecreateNavigationController = false
        } else {
            navigationViewController!.prepareViewLoading(
                navigationRoutes: navigationRoutes,
                navigationOptions: navigationOptions
            )
        }

        let navigationViewController = navigationViewController!

        navigationViewController.showsEndOfRouteFeedback = false
        navigationViewController.showsContinuousAlternatives = currentDisableAlternativeRoutes != true
        navigationViewController.usesNightStyleWhileInTunnel = false
        navigationViewController.automaticallyAdjustsStyleForTimeOfDay = false

        let navigationMapView = navigationViewController.navigationMapView
        navigationMapView!.puckType = .puck2D(.navigationDefault)
        navigationMapView!.puckBearing = .course
        navigationMapView!.mapView.location.options.puckBearingEnabled = true
        navigationMapView!.waypointColor = .clear
        navigationMapView!.waypointStrokeColor = .clear
        plannedStyleSubscription = navigationMapView!.mapView.mapboxMap.onStyleLoaded.observe { [weak self] _ in self?.drawPlannedRoute() }
        if plannedMode {
            navigationMapView!.routeColor = .clear
            navigationMapView!.routeAlternateColor = .clear
            navigationMapView!.routeCasingColor = .clear
            navigationMapView!.traversedRouteColor = .clear
            navigationMapView!.maneuverArrowColor = .clear
            navigationMapView!.maneuverArrowStrokeColor = .clear
        }

        if(initialLocation != nil && newNavigationControllerRequired){
            hasAppliedInitialCamera = true
            navigationMapView!.mapView.mapboxMap.setCamera(to: CameraOptions(center: initialLocation!, zoom: effectiveInitialFollowingZoom, pitch: CGFloat(NavigationCameraController.defaultFollowingPitch)))
        }

        let style = resolvedMapStyleURI()
        navigationMapView!.mapView.mapboxMap.loadStyle(style, completion: { _ in
            navigationMapView!.localizeLabels(locale: self.currentLocale)
            do{
                try navigationMapView!.mapView.mapboxMap.localizeLabels(into: self.currentLocale)
            } catch {}
            self.addCustomRasterLayer()
            self.updateMarkers()
            self.drawPlannedRoute()
        })


        let cancelButton = navigationViewController.navigationView.bottomBannerContainerView.findViews(subclassOf: CancelButton.self)[0]
        cancelButton.addTarget(self, action: #selector(cancelButtonClicked), for: .touchUpInside)

        if !showCancelButton {
            cancelButton.isHidden = true
        }

        navigationViewController.delegate = self
        if navigationViewController.parent !== self {
            addChild(navigationViewController)
            view.addSubview(navigationViewController.view)
            navigationViewController.view.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                navigationViewController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 0),
                navigationViewController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: 0),
                navigationViewController.view.topAnchor.constraint(equalTo: view.topAnchor, constant: 0),
                navigationViewController.view.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: 0),
            ])
            navigationViewController.didMove(toParent: self)
        }

        // Add bottom legend label if it doesn't exist
        if bottomLegendLabel == nil {
            let label = UILabel()
            label.translatesAutoresizingMaskIntoConstraints = false
            label.textColor = UIColor.darkGray
            label.font = UIFont.systemFont(ofSize: 12, weight: .regular)
            label.textAlignment = .center
            label.backgroundColor = .clear

            label.text = currentBottomLegend
            bottomLegendLabel = label
            navigationViewController.view.addSubview(label)

            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: navigationViewController.view.centerXAnchor),
                label.bottomAnchor.constraint(equalTo: navigationViewController.navigationView.bottomBannerContainerView.topAnchor, constant: -10),
                label.heightAnchor.constraint(equalToConstant: 24)
            ])
        }

        updateTripProgressVisibility()
        plannedPuckRenderSubscription?.cancel()
        plannedFallbackLocationProvider.reset()
        plannedFallbackMap?.removeFromSuperview()
        plannedFallbackMap = nil
        plannedPuckRenderSubscription = navigationMapView!.mapView.location.onPuckRender.observeNext { [weak self, weak navigationMapView] _ in
            guard let self = self, let mapView = navigationMapView?.mapView else { return }
            self.plannedRenderer.ensurePuckAbovePlannedLayers(on: mapView)
        }
        cameraController.setLocale(currentLocale)
        cameraController.setFollowingZoom(currentFollowingZoom)
        cameraController.attach(
            to: navigationViewController,
            planned: plannedMode,
            coordinates: plannedCoordinates,
            preserving: previousCameraState
        )
        mapboxNavigation!.tripSession().startActiveGuidance(with: navigationRoutes, startLegIndex: 0)
        cameraController.restore(previousCameraState)
        installNavigationIndicators()
        refreshPlannedInstructions()
        drawPlannedRoute()
        if let label = plannedProgressLabel { view.bringSubviewToFront(label) }
    }
}
extension ExpoMapboxNavigationViewController: NavigationViewControllerDelegate {
    func navigationViewController(
        _ navigationViewController: NavigationViewController,
        didUpdate progress: RouteProgress,
        with location: CLLocation,
        rawLocation: CLLocation
    ) {
        if plannedMode {
            if progress.route == installedGuidanceRoute {
                latestGuidanceProgress = progress
            }
            refreshPlannedInstructions()
        }
    }

    func navigationViewController(_ navigationViewController: NavigationViewController, didRerouteAlong route: Route) {
        onEvent?("onRoutesLoaded", [
            "routes": [
                "mainRoute": convertRoute(route: route),
                "alternativeRoutes": []
            ]
        ])
    }

    func navigationViewControllerDidDismiss(
        _ navigationViewController: NavigationViewController,
        byCanceling canceled: Bool
    ) { }
}

extension ExpoMapboxNavigationViewController: AnnotationInteractionDelegate {
    func annotationManager(_ manager: AnnotationManager, didDetectTappedAnnotations annotations: [Annotation]) {
        guard let pointAnnotation = annotations.first as? PointAnnotation else { return }

        // Extract marker data from userInfo
        if let markerDataString = pointAnnotation.userInfo?["markerData"] as? String,
           let markerData = markerDataString.data(using: .utf8),
           let markerDict = try? JSONSerialization.jsonObject(with: markerData) as? [String: Any] {
            onEvent?("onMarkerPress", markerDict)
        }
    }
}

extension UIColor {
    func toHexString() -> String {
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        getRed(&r, green: &g, blue: &b, alpha: &a)
        return String(format: "%02X%02X%02X", Int(r * 255), Int(g * 255), Int(b * 255))
    }
}

extension UIView {
    func findViews<T: UIView>(subclassOf: T.Type) -> [T] {
        return recursiveSubviews.compactMap { $0 as? T }
    }

    var recursiveSubviews: [UIView] {
        return subviews + subviews.flatMap { $0.recursiveSubviews }
    }
}
