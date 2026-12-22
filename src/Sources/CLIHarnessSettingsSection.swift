import SwiftUI

/// Settings shows both parts together until it places them itself.
struct CLIHarnessSettingsSection: View {
    var proxyPort: Int = 0

    var body: some View {
        ToolSetupSection()
        UninstallSection()
    }
}
