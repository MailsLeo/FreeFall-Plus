import Foundation
import Testing
@testable import FreefallCore

@Suite struct CompatibleEndpointTests {
    @Test func endpointAndSpec() throws {
        let endpoint = try #require(CompatibleEndpoint(" https://API.example.com/proxy/v1/chat/completions/ "))
        #expect(endpoint.base == "https://api.example.com/proxy/v1")
        #expect(endpoint.completions == "https://api.example.com/proxy/v1/chat/completions")
        #expect(endpoint == CompatibleEndpoint("https://api.example.com/proxy/v1/"))
        #expect(endpoint.account != CompatibleEndpoint("https://api.example.com/other")?.account)
        #expect(BrainLaunch.spec(provider: CompatibleEndpoint.name, model: " org/model:7b ") == "openai-compatible:org/model:7b")
        for bad in ["", "ftp://api.example.com", "http://abcd.org", "https://u:p@host",
                    "https://host/v1?key=bad", "https://host/#fragment", "https://host:65536", "http://localhost.evil/v1"] {
            #expect(CompatibleEndpoint(bad) == nil)
        }
        #expect(CompatibleEndpoint("http://127.0.0.1:8080/v1")?.base == "http://127.0.0.1:8080/v1")
        #expect(CompatibleEndpoint("http://[::1]:8080/v1")?.base == "http://[::1]:8080/v1")
    }

    @Test func disclosureAndEnvironment() throws {
        let endpoint = try #require(CompatibleEndpoint("https://first.example:8080/v1"))
        let env = endpoint.environment([CompatibleEndpoint.keyVariable: "unrelated"])
        #expect(env[CompatibleEndpoint.keyVariable] == nil)
        #expect(env[CompatibleEndpoint.urlVariable] == endpoint.base)
        func recipients(_ url: String) -> [String] {
            Disclosure.recipients(provider: CompatibleEndpoint.name, liveProvider: nil, openAIKey: false, localBaseURL: url)
        }
        #expect(recipients("http://localhost:8080/v1").isEmpty)
        #expect(recipients(endpoint.base) == ["first.example:8080"])
        var consent = Disclosure.Consent()
        consent.accept(recipients(endpoint.base))
        #expect(!consent.covers(recipients("https://second.example/v1")))
        #expect(Disclosure.notesRecipient(provider: CompatibleEndpoint.name, model: nil, localBaseURL: endpoint.base) == "first.example:8080")
    }

    @Test func probe() throws {
        let ep = try #require(CompatibleEndpoint("https://test.invalid/v1"))
        let r = try CompatibleProbe.request(ep, model: "vision", key: "sample")
        #expect(r.value(forHTTPHeaderField: "Authorization") == "Bearer sample")
        #expect(r.url?.absoluteString == ep.completions)
        let body = try #require(r.httpBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["stream"] as? Bool == true)
        #expect(json["model"] as? String == "vision")
        #expect(CompatibleProbe.hasContent(#"data: {"choices":[{"delta":{"content":"blue"}}]}"#))
        #expect(!CompatibleProbe.hasContent("data: [DONE]"))
        #expect(!CompatibleProbe.hasContent(#"data: {"choices":[]}"#))
    }
}
