#!/usr/bin/env python3
"""Run the account isolation XCTest cases against production objects with CLT only.

All credentials used by these cases are synthetic and live in temporary directories.
With Xcode installed, the same cases also run normally through `swift test`.
Pass class names to run only those.
"""
from pathlib import Path
import os
import re
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[1]
subprocess.run(["swift", "build", "-j", "4"], cwd=root / "src", check=True)
build = (root / "src/.build/debug").resolve()
objects = [str(p) for target in ["CLIProxyMenuBar", "Yams", "CYaml"]
           for p in (build / (target + ".build")).rglob("*.o") if p.name != "main.swift.o"
           # Swift leaves the object of a deleted source behind, and linking it fails.
           and (target != "CLIProxyMenuBar" or p.name == "resource_bundle_accessor.swift.o"
                or (root / "src/Sources" / p.name[:-2]).exists())]
compiler = ["swiftc", "-parse-as-library", "-I", str(build / "Modules"),
            "-I", str(root / "src/.build/checkouts/Yams/Sources/CYaml/include"),
            "-F", str(build), "-framework", "Sparkle", "-Xlinker", "-rpath", "-Xlinker", str(build)]
test_classes = [
    "GlobalAccountIsolationTests",
    "MultiAccountIsolationTests",
    "ManualTokenImporterTests",
    "TokenRefreshServiceTests",
    "GrokUsageSyncTests",
    "ClaudeProtocolTests",
    "ClaudeNativeSessionRefreshTests",
    "KiroProxyUsageTests",
    "AntigravityCLISwitchTests",
    "AntigravitySwitchTests",
    "AntigravityManualChoiceTests",
    "AppInstanceTests",
    "ClaudeDesktopSessionTests",
    "ProviderModelDiscoveryTests",
    "KiroAccountSwitchTests",
    "KiroProfileArnTests",
    "T3AntigravityInstancesTests",
    "OAuthCallbackPasteTests",
    "UsagePromotionTests",
    "LocalRequestGuardTests",
    "FoundationTests",
    "ToolSetupTests",
    "UninstallerTests",
    "KiroHistoryRepairTests",
    "KiroRequestTests",
    "UpdateControllerTests",
    "LegacyMigrationTests",
    "ConfigComposerTests",
    "ModelAliasMapperTests",
    "ProxyRequestRewriterTests",
    "ProxyServerTests",
    "ConsoleSettingsTests",
    "ProxyControllerTests",
    "DiagnosticsExporterTests",
    "UsagePollerTests",
    "UsageLimitParsingTests",
    "UsageStoreTests",
    "ClaudePlanFormatterTests",
    "LocalTokenCostScannerTests",
    "LocalUsageRoutingTests",
    "LocalUsageAggregatorsTests",
    "LocalUsageAttributionTests",
    "TokenPricingCatalogTests",
    "RemotePricingCatalogTests",
    "UsageDailyStoreTests",
    "QuotaWakeTests",
    "UsageForecastTests",
    "QuotaPoolTests",
    "RateLimitResetTests",
    "UsageIntegrationWiringTests",
    "ProviderWiringTests",
    "AccountRenewalTests",
    "ClaudeAccountStoreTests",
    "AccountSwitchTests",
    "CodexSeatSwitchTests",
    "UsageAlertTests",
    "AccountLimitsTests",
    "AccountControlsTests",
    "ContrastTests",
]
only = sys.argv[1:]
if only: test_classes = only
test_sources = [(name, (root / f"src/Tests/{name}.swift").read_text()) for name in test_classes]
methods = [(name, method, asynchronous, throwing) for name, source in test_sources
           for method, asynchronous, throwing in re.findall(r"func (test\w+)\(\)( async)?( throws)?\s*\{", source)]
shim = r'''
import Foundation
@testable import CLIProxyMenuBar
class XCTestCase {}
struct XCTSkip: Error {
    let message: String
    init(_ message: String) { self.message = message }
}
private var skips = 0
private var failures = 0
func XCTFail(_ message: String = "", file: StaticString = #file, line: UInt = #line) {
    failures += 1
    print("FAIL \(file):\(line): \(message)")
}
func XCTAssertEqual<T: Equatable>(_ a: T, _ b: T, _ message: String = "", file: StaticString = #file, line: UInt = #line) {
    if a != b { XCTFail(message.isEmpty ? "Values differ" : message, file: file, line: line) }
}
func XCTAssertEqual(_ a: Double, _ b: Double, accuracy: Double, _ message: String = "", file: StaticString = #file, line: UInt = #line) {
    if abs(a - b) > accuracy { XCTFail("Values differ", file: file, line: line) }
}
func XCTAssertNotEqual<T: Equatable>(_ a: T, _ b: T, _ message: String = "", file: StaticString = #file, line: UInt = #line) {
    if a == b { XCTFail(message.isEmpty ? "Expected different values" : message, file: file, line: line) }
}
func XCTAssertGreaterThan<T: Comparable>(_ a: T, _ b: T, _ message: String = "", file: StaticString = #file, line: UInt = #line) {
    if !(a > b) { XCTFail(message.isEmpty ? "Expected greater value" : message, file: file, line: line) }
}
func XCTAssertGreaterThanOrEqual<T: Comparable>(_ a: T, _ b: T, _ message: String = "", file: StaticString = #file, line: UInt = #line) {
    if !(a >= b) { XCTFail(message.isEmpty ? "Expected greater or equal value" : message, file: file, line: line) }
}
func XCTAssertLessThan<T: Comparable>(_ a: T, _ b: T, _ message: String = "", file: StaticString = #file, line: UInt = #line) {
    if !(a < b) { XCTFail(message.isEmpty ? "Expected smaller value" : message, file: file, line: line) }
}
func XCTAssertLessThanOrEqual<T: Comparable>(_ a: T, _ b: T, _ message: String = "", file: StaticString = #file, line: UInt = #line) {
    if !(a <= b) { XCTFail(message.isEmpty ? "Expected smaller or equal value" : message, file: file, line: line) }
}
func XCTAssertFalse(_ value: Bool, _ message: String = "", file: StaticString = #file, line: UInt = #line) {
    if value { XCTFail(message.isEmpty ? "Expected false" : message, file: file, line: line) }
}
func XCTAssertTrue(_ value: Bool, _ message: String = "", file: StaticString = #file, line: UInt = #line) {
    if !value { XCTFail(message.isEmpty ? "Expected true" : message, file: file, line: line) }
}
func XCTAssertNil<T>(_ value: T?, _ message: String = "", file: StaticString = #file, line: UInt = #line) {
    if value != nil { XCTFail("Expected nil", file: file, line: line) }
}
func XCTAssertNotNil<T>(_ value: T?, _ message: String = "", file: StaticString = #file, line: UInt = #line) {
    if value == nil { XCTFail("Expected a value", file: file, line: line) }
}
func XCTUnwrap<T>(_ value: T?, file: StaticString = #file, line: UInt = #line) throws -> T {
    guard let value else {
        XCTFail("Expected a value", file: file, line: line)
        throw NSError(domain: "AccountIsolation", code: 1)
    }
    return value
}
'''
calls = "\n".join(
    f'        do {{ {"try " if throwing else ""}{"await " if asynchronous else ""}{name}().{method}(); print("Checked {method}") }}'
    + (rf' catch let skip as XCTSkip {{ skips += 1; print("Skipped {method}: \(skip.message)") }} catch {{ XCTFail("{method}: \(error)") }}' if throwing else "")
    for name, method, asynchronous, throwing in methods)
runner = '''
@main struct AccountIsolationChecks {
    static func main() async throws {
        // No case may touch the real app's bookkeeping, even one that forgets to say so.
        let bookkeeping = FileManager.default.temporaryDirectory.appendingPathComponent("viberouter-bookkeeping-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: bookkeeping) }
        AccountRenewal.directory = bookkeeping.appendingPathComponent("renewal")
        AccountHealth.storeURL = bookkeeping.appendingPathComponent("health.json")
''' + calls + rf'''
        if failures > 0 {{ exit(1) }}
        print("Passed \({len(methods)} - skips) regression cases; \(skips) opt-in cases skipped")
    }}
}}
'''
with tempfile.TemporaryDirectory(prefix="viberouter-account-verification-") as directory:
    source = Path(directory) / "AccountIsolationChecks.swift"
    binary = Path(directory) / "account-isolation"
    source.write_text(shim + runner)
    sources = [str(source)]
    for name, tests in test_sources:
        test_file = Path(directory) / f"{name}.swift"
        test_file.write_text(tests.replace("import XCTest\n", "import Foundation\n"))
        sources.append(str(test_file))
    # Exit quietly: the compiler has already said what is wrong, and a traceback would bury it.
    if subprocess.run([*compiler, *sources, *objects, "-o", str(binary)]).returncode: sys.exit("The tests do not compile.")
    # The app's folders, log and preferences go to a throwaway home, never to the real one.
    home = Path(directory) / "home"
    home.mkdir()
    environment = {**os.environ, "CFFIXED_USER_HOME": str(home)}
    subprocess.run([str(binary)], cwd=root, check=True, env=environment)
    if only: sys.exit()
    for name in ["ZAIAPIKeyStoreSpec", "CustomProviderCredentialStoreSpec", "AntigravityCLITokenSpec", "AntigravityACPTokenSpec", "ClaudeLoginExpirySpec"]:
        spec_source = Path(directory) / f"{name}.swift"
        spec_binary = Path(directory) / name
        spec_source.write_text("@testable import CLIProxyMenuBar\n" + (root / f"src/Verification/{name}.swift").read_text())
        subprocess.run([*compiler, str(spec_source), *objects, "-o", str(spec_binary)], check=True)
        subprocess.run([str(spec_binary)], cwd=root, check=True, env=environment)

    reopen_binary = Path(directory) / "app-reopen"
    subprocess.run([*compiler, str(root / "src/Verification/AppReopenSpec.swift"), *objects, "-o", str(reopen_binary)], check=True)
    subprocess.run([str(reopen_binary)], cwd=root, check=True, env=environment)
