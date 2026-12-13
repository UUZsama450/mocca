import Foundation

@main struct MistralProviderSettingsChecks {
    static var assertions = 0
    static func check(_ value: Bool, _ label: String) {
        assertions += 1
        precondition(value, label)
    }
    static func main() throws {
        var fresh = ProviderConfiguration.new(type: .mistral)
        check(fresh.type == .mistral && fresh.baseURL == "https://api.mistral.ai/v1", "New Mistral configuration defaults")
        check(fresh.apiKey.isEmpty && fresh.models.isEmpty, "No account or models inserted")
        check(fresh.resolvedBrandIcon == .mistral && fresh.type.brandIcon == .mistral, "Official logo selected")
        check(ProviderPreset.all.count == 8 && !ProviderPreset.all.contains { $0.type == .mistral }, "Default provider list preserved")
        let oldData = Data(#"{"id":"DAB37117-3842-4C8C-AFE0-B498E6EA1444","type":"openai","name":"My Mistral","apiKey":"fixture-key","baseURL":"https://api.mistral.ai/v1","chatPath":"/chat/completions","models":[{"id":"mistral-small-latest","builtInTools":["code_interpreter"],"mistralPremiumSearch":true}],"customHeaders":[{"name":"X-Test","value":"preserve"}],"useResponsesAPI":true}"#.utf8)
        let old = try JSONDecoder().decode(ProviderConfiguration.self, from: oldData)
        check(old.type == .openAI && MistralRequestPolicy.supportsNativeAPI(old), "Legacy configuration needs no migration")
        var updated = old
        updated.type = .mistral
        let saved = try JSONDecoder().decode(ProviderConfiguration.self, from: JSONEncoder().encode(updated))
        check(saved.type == .mistral && saved.id == old.id, "Explicit type survives serialization with provider identity")
        var before = try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as! [String: Any]
        var after = try JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as! [String: Any]
        before.removeValue(forKey: "type"); after.removeValue(forKey: "type")
        check(NSDictionary(dictionary: before).isEqual(to: after), "Type change retains all model, tool, key and custom settings")
        check(saved.models.first?.mistralPremiumSearch == true && saved.models.first?.builtInTools == [.codeInterpreter], "Existing tool choices retained")
        fresh.baseURL = "https://gateway.example/mistral/v1"
        fresh.name = "Personal gateway"
        check(MistralRequestPolicy.supportsNativeAPI(fresh) && MistralRequestPolicy.usesNativeChat(fresh), "Explicit type determines native protocol for custom base")
        check(MistralRequestPolicy.conversationsBaseURL(fresh) == fresh.baseURL, "Explicit type honors configured endpoint")
        check(fresh.resolvedBrandIcon == .mistral, "Renamed custom endpoint retains Mistral icon")
        fresh.brandIcon = .openRouter
        check(!fresh.isOpenRouter, "A stale decorative icon cannot select OpenRouter transport")
        fresh.type = .openAI
        check(!MistralRequestPolicy.supportsNativeAPI(fresh), "Generic OpenAI gateways do not become Mistral implicitly")
        fresh.brandIcon = nil
        fresh.name = "OpenRouter Mistral"
        check(fresh.isOpenRouter, "Existing provider-name routing precedence preserved")
        check(MistralRequestPolicy.conversationsBaseURL(old) == "https://api.mistral.ai/v1", "Legacy official endpoint preserved")
        for model in ["mistralai/mistral-small-2603", "magistral-medium-latest", "codestral-latest"] {
            check(ProviderBrandIcon.inferredModel(id: model, catalogName: nil) == .mistral, "Mistral model brand: \(model)")
        }
        check(ProviderBrandIcon.inferredModel(id: "mistralai/gpt-4.1", catalogName: nil) == .openAI, "Model identity overrides namespace")
        let report: [String: Any] = ["status": "PASS", "assertions": assertions]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
        print("PASS: \(assertions) provider settings assertions")
    }
}
