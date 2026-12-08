import Foundation

@main
struct NavigationCameraTests {
    static func main() {
        let policy = NavigationCameraPolicy()

        // Starts in following mode with overview visible and recenter hidden.
        precondition(policy.mode == .following)
        precondition(policy.shouldFollowLocationUpdates)
        precondition(policy.buttonState == NavigationCameraButtonState(isOverviewVisible: true, isRecenterVisible: false))

        // Manual pan/zoom switches to idle, stops location re-centering, and reveals recenter button.
        policy.userDidInteractWithMap()
        precondition(policy.mode == .idle)
        precondition(!policy.shouldFollowLocationUpdates)
        precondition(policy.buttonState == NavigationCameraButtonState(isOverviewVisible: false, isRecenterVisible: true))

        // Viewport replacement while idle intercepts SDK .following reset back to .idle.
        policy.willReassignViewportDataSource()
        precondition(policy.didObserveCameraState(.following) == .idle)
        precondition(policy.mode == .idle)
        precondition(policy.buttonState == NavigationCameraButtonState(isOverviewVisible: false, isRecenterVisible: true))

        // Requesting full route overview switches buttons to recenter mode and disables auto-follow.
        policy.requestOverview()
        precondition(policy.mode == .overview)
        precondition(!policy.shouldFollowLocationUpdates)
        precondition(policy.buttonState == NavigationCameraButtonState(isOverviewVisible: false, isRecenterVisible: true))

        // Transitioning from fallback map to NavigationViewController preserves non-following mode.
        policy.userDidInteractWithMap()
        policy.prepareForAttachment(preserving: .idle)
        precondition(policy.didObserveCameraState(.following) == .idle)
        precondition(policy.mode == .idle)

        // Explicit recenter re-enables following and swaps buttons back to overview.
        policy.requestFollowing()
        precondition(policy.mode == .following)
        precondition(policy.shouldFollowLocationUpdates)
        precondition(policy.buttonState == NavigationCameraButtonState(isOverviewVisible: true, isRecenterVisible: false))
        precondition(policy.didObserveCameraState(.following) == nil)

        // Reset restores default following state.
        policy.requestOverview()
        policy.reset()
        precondition(policy.mode == .following)
        precondition(policy.buttonState == NavigationCameraButtonState(isOverviewVisible: true, isRecenterVisible: false))

        // ObjectiveCTargetInspector safely reads NSSet targets containing pure Swift non-Hashable objects and NSNull.
        final class PureSwiftTarget {
            @objc func overview(_ sender: Any) {}
        }
        final class MockControlWithTargets: NSObject {
            private let targetsSet: NSSet
            init(targets: [Any]) {
                self.targetsSet = NSSet(array: targets)
            }
            @objc func allTargets() -> NSSet {
                targetsSet
            }
        }
        let pureTarget = PureSwiftTarget()
        let controlWithPureAndNull = MockControlWithTargets(targets: [pureTarget, NSNull()])
        let rawTargets = ObjectiveCTargetInspector.rawTargets(of: controlWithPureAndNull)
        precondition(rawTargets.count == 2)
        precondition(rawTargets.contains { ($0 as AnyObject?) === pureTarget })
        precondition(rawTargets.contains { $0 == nil })

        let objectWithoutAllTargets = NSObject()
        precondition(ObjectiveCTargetInspector.rawTargets(of: objectWithoutAllTargets).isEmpty)

        // PlannedRouteLayerOrder keeps route lines and endpoints below the puck layer across styles.
        let streetsLayers = ["land", "road", "road-label", "water", "puck"]
        precondition(PlannedRouteLayerOrder.routeLineInsertBelowLayerId(in: streetsLayers) == "road-label")
        precondition(PlannedRouteLayerOrder.endpointsInsertBelowLayerId(in: streetsLayers) == "puck")
        precondition(PlannedRouteLayerOrder.puckLayerNeedingPromotion(in: streetsLayers) == nil)

        let standardLayers = ["land", "water", "puck"]
        precondition(PlannedRouteLayerOrder.routeLineInsertBelowLayerId(in: standardLayers) == "puck")
        precondition(PlannedRouteLayerOrder.endpointsInsertBelowLayerId(in: standardLayers) == "puck")

        let routeAbovePuckLayers = ["land", "puck", "moc-planned-route-casing", "moc-planned-route-line"]
        precondition(PlannedRouteLayerOrder.puckLayerNeedingPromotion(in: routeAbovePuckLayers) == "puck")

        let endpointsAbovePuckLayers = ["land", "puck", "moc-route-endpoints-circle", "moc-route-endpoints-symbol"]
        precondition(PlannedRouteLayerOrder.puckLayerNeedingPromotion(in: endpointsAbovePuckLayers) == "puck")

        let puck3DLayers = ["land", "puck-model-layer", "moc-planned-route-line"]
        precondition(PlannedRouteLayerOrder.routeLineInsertBelowLayerId(in: puck3DLayers) == "puck-model-layer")
        precondition(PlannedRouteLayerOrder.endpointsInsertBelowLayerId(in: puck3DLayers) == "puck-model-layer")
        precondition(PlannedRouteLayerOrder.puckLayerNeedingPromotion(in: puck3DLayers) == "puck-model-layer")

        let roadLabelAbovePuckLayers = ["land", "puck", "road-label"]
        precondition(PlannedRouteLayerOrder.routeLineInsertBelowLayerId(in: roadLabelAbovePuckLayers) == "puck")

        print("iOS NavigationCameraPolicy tests passed")
    }
}

