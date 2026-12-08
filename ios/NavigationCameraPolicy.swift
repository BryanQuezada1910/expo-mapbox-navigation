import Foundation

/// Normalized camera following state used across UIKit NavigationViewController and fallback MapView.
enum NavigationCameraMode: Equatable {
    case idle
    case following
    case overview
}

/// Exclusive visibility state for the Android-parity camera controls.
struct NavigationCameraButtonState: Equatable {
    let isOverviewVisible: Bool
    let isRecenterVisible: Bool
}

/// Pure state coordinator that keeps manual user pan/zoom gestures in `.idle`
/// and prevents asynchronous viewport reassignments from snapping the camera back to `.following`.
final class NavigationCameraPolicy {
    private(set) var mode: NavigationCameraMode = .following
    private(set) var pendingPreservedMode: NavigationCameraMode?

    var buttonState: NavigationCameraButtonState {
        NavigationCameraButtonState(
            isOverviewVisible: mode == .following,
            isRecenterVisible: mode != .following
        )
    }

    var shouldFollowLocationUpdates: Bool {
        mode == .following
    }

    func userDidInteractWithMap() {
        mode = .idle
        pendingPreservedMode = nil
    }

    func requestOverview() {
        mode = .overview
        pendingPreservedMode = nil
    }

    func requestFollowing() {
        mode = .following
        pendingPreservedMode = nil
    }

    func prepareForAttachment(preserving previousMode: NavigationCameraMode?) {
        if let previousMode = previousMode {
            mode = previousMode
        }
        pendingPreservedMode = mode == .following ? nil : mode
    }

    func willReassignViewportDataSource() {
        if mode != .following {
            pendingPreservedMode = mode
        }
    }

    /// Reconciles an SDK camera state emission with any preserved non-following state.
    /// Returns a mode to immediately re-apply if the SDK unexpectedly reset to `.following`.
    func didObserveCameraState(_ observed: NavigationCameraMode) -> NavigationCameraMode? {
        if observed == .following, let preserved = pendingPreservedMode {
            pendingPreservedMode = nil
            mode = preserved
            return preserved
        }
        if observed != .following {
            pendingPreservedMode = nil
        }
        mode = observed
        return nil
    }

    func reset() {
        mode = .following
        pendingPreservedMode = nil
    }
}

enum ObjectiveCTargetInspector {
    /// Enumerates Objective-C `allTargets` on a `UIControl`-like object without bridging
    /// `NSSet` into Swift `Set<AnyHashable>`. Bridging into `Set<AnyHashable>` aborts with
    /// `SIGABRT` when any target is a pure Swift class that does not conform to `Hashable`
    /// (e.g. `MapboxNavigationUIKit.OrnamentsController`).
    static func rawTargets(of control: NSObject) -> [Any?] {
        let selector = NSSelectorFromString("allTargets")
        guard control.responds(to: selector),
              let targetsSet = control.perform(selector)?.takeUnretainedValue() as? NSSet else {
            return []
        }
        return targetsSet.allObjects.map { element in
            (element is NSNull) ? nil : element
        }
    }
}

enum PlannedRouteLayerOrder {
    static let puckLayerIds = ["puck", "puck-model-layer"]
    static let routeCasingLayerId = "moc-planned-route-casing"
    static let routeLineLayerId = "moc-planned-route-line"
    static let endpointsCircleLayerId = "moc-route-endpoints-circle"
    static let endpointsSymbolLayerId = "moc-route-endpoints-symbol"
    static let roadLabelLayerId = "road-label"

    static var allPlannedLayerIds: [String] {
        [routeCasingLayerId, routeLineLayerId, endpointsCircleLayerId, endpointsSymbolLayerId]
    }

    static func activePuckLayerId(in layerIds: [String]) -> String? {
        puckLayerIds.first { layerIds.contains($0) }
    }

    /// Returns the layer ID below which planned route line/casing layers should be inserted.
    /// Prefers `road-label` when it exists below the puck (or when no puck layer exists yet);
    /// otherwise inserts directly below the active puck layer so the route never covers the arrow.
    static func routeLineInsertBelowLayerId(in layerIds: [String]) -> String? {
        let puckId = activePuckLayerId(in: layerIds)
        let puckIndex = puckId.flatMap { layerIds.firstIndex(of: $0) }
        if let roadLabelIndex = layerIds.firstIndex(of: roadLabelLayerId) {
            if let puckIndex = puckIndex, roadLabelIndex >= puckIndex {
                return puckId
            }
            return roadLabelLayerId
        }
        return puckId
    }

    /// Returns the layer ID below which endpoint A/B layers should be inserted.
    static func endpointsInsertBelowLayerId(in layerIds: [String]) -> String? {
        activePuckLayerId(in: layerIds)
    }

    /// Returns the active puck layer ID if any planned route or endpoint layer currently sits
    /// above it in the style stack (meaning the puck must be promoted back to the top).
    static func puckLayerNeedingPromotion(in layerIds: [String]) -> String? {
        guard let puckId = activePuckLayerId(in: layerIds),
              let puckIndex = layerIds.firstIndex(of: puckId) else {
            return nil
        }
        let maxPlannedIndex = allPlannedLayerIds.compactMap { layerIds.firstIndex(of: $0) }.max()
        guard let maxPlannedIndex = maxPlannedIndex, maxPlannedIndex > puckIndex else {
            return nil
        }
        return puckId
    }
}

