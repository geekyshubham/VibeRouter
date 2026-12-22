import SwiftUI

/// Keeps the old name until Settings places `ToolSetupSection` itself.
struct CLIHarnessSettingsSection: View {
    var proxyPort: Int = 0

    var body: some View {
        ToolSetupSection()
    }
}
