import SwiftUI

/// Package tests need an app to run in on a device. It must not link the package: the tests have their
/// own copy.
@main struct TestHost: App {
    var body: some Scene { WindowGroup { Color.clear } }
}
