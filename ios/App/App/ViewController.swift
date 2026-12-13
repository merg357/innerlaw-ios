import UIKit
import Capacitor

/// Bridge view controller for The Inner Law. Registers the app-local
/// InnerLawBridgePlugin plugin before the page loads.
class ViewController: CAPBridgeViewController {
    override func capacitorDidLoad() {
        bridge?.registerPluginInstance(InnerLawBridgePlugin())
    }
}
