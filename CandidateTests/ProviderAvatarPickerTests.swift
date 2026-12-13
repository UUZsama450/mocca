import XCTest
@testable import Mocca

final class ProviderAvatarPickerTests: XCTestCase {
    func testRetiredManualChoicesStillIdentifyAndRoundTripExistingProviders() throws {
        let retired: [(ProviderBrandIcon, String, String)] = [
            (.alibabaCloud, "阿里云", "https://dashscope.aliyuncs.com/compatible-mode/v1"),
            (.byteDance, "字节跳动", "https://ark.cn-beijing.volces.com/api/v3"),
            (.aiHubMix, "AIhubmix", "https://aihubmix.com/v1"),
            (.tensdaq, "Tensdaq", "https://tensdaq-api.example/v1")
        ]
        XCTAssertEqual(ProviderBrandIcon.avatarPickerCases, [.openAI, .gemini, .claude, .deepSeek, .grok, .openRouter, .zhipu, .siliconFlow, .mistral])
        for (icon, name, url) in retired {
            XCTAssertEqual(ProviderBrandIcon.inferred(name: name, baseURL: ""), icon)
            XCTAssertEqual(ProviderBrandIcon.inferred(name: "My endpoint", baseURL: url), icon)
            var old = try XCTUnwrap(ProviderPreset.all.first?.configuration)
            old.name = "My custom label"
            old.baseURL = "https://fixture.invalid/v1"
            old.brandIcon = icon
            let loaded = try JSONDecoder().decode(ProviderConfiguration.self, from: JSONEncoder().encode(old))
            XCTAssertEqual(loaded.brandIcon, icon)
            XCTAssertEqual(loaded.resolvedBrandIcon, icon)
            XCTAssertEqual(loaded.type, old.type)
            XCTAssertEqual(loaded.baseURL, old.baseURL)
            XCTAssertEqual(ProviderBrandIcon.fromLegacyAvatar(type: "lobehub", value: icon.rawValue), icon)
        }
    }
}
