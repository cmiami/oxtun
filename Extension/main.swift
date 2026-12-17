import Foundation
import NetworkExtension

// A system extension supplies its own entry point: this registers the
// provider classes named in Info.plist (NEProviderClasses) with the
// NetworkExtension daemon, then parks the main thread.
autoreleasepool {
    NEProvider.startSystemExtensionMode()
}
dispatchMain()
