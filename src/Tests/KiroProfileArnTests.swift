import XCTest
@testable import CLIProxyMenuBar

final class KiroProfileArnTests: XCTestCase {
    func testPicksProfileInLoginRegion() {
        let json: [String: Any] = ["profiles": [
            ["arn": "arn:aws:codewhisperer:eu-central-1:1:profile/EU", "profileName": "KiroProfile-eu-central-1"],
            ["arn": "arn:aws:codewhisperer:us-east-1:1:profile/US", "profileName": "KiroProfile-us-east-1"],
        ]]
        XCTAssertEqual(KiroAWSAuth.profileArn(fromListProfiles: json, region: "us-east-1"), "arn:aws:codewhisperer:us-east-1:1:profile/US")
    }

    func testFallsBackToFirstProfile() {
        let json: [String: Any] = ["profiles": [["arn": "arn:aws:codewhisperer:eu-central-1:1:profile/EU"]]]
        XCTAssertEqual(KiroAWSAuth.profileArn(fromListProfiles: json, region: "us-east-1"), "arn:aws:codewhisperer:eu-central-1:1:profile/EU")
    }

    func testBuilderIDHasNoProfile() {
        XCTAssertNil(KiroAWSAuth.profileArn(fromListProfiles: ["profiles": []], region: "us-east-1"))
        XCTAssertNil(KiroAWSAuth.profileArn(fromListProfiles: [:], region: "us-east-1"))
    }

    func testExistingArnIsKeptWithoutNetwork() async {
        let record: [String: Any] = ["profile_arn": "arn:aws:codewhisperer:us-east-1:1:profile/KEEP", "access_token": "x"]
        let result = await KiroAWSAuth.withProfileArn(record)
        XCTAssertEqual(result["profile_arn"] as? String, "arn:aws:codewhisperer:us-east-1:1:profile/KEEP")
    }
}
