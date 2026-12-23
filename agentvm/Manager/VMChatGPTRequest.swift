import CoreFoundation
import Foundation

enum VMChatGPTRequest {
    static func encode(_ data: Data, allowedModels: Set<String>) throws -> Data? {
        guard let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let selected = body["model"] as? String, selected.utf8.allSatisfy({ $0 < 128 }),
            allowedModels.contains(selected),
            let stream = body["stream"] as? NSNumber, CFGetTypeID(stream) == CFBooleanGetTypeID(), stream.boolValue,
            body["background"] == nil || (body["background"] as? Bool) == false,
            body["previous_response_id"] == nil || body["previous_response_id"] is NSNull,
            body["conversation"] == nil || body["conversation"] is NSNull,
            body["tool_choice"] == nil || ["auto", "none", "required"].contains(body["tool_choice"] as? String ?? ""),
            let input = body["input"] as? [[String: Any]]
        else { return nil }
        var history: [[String: Any]] = []
        for var item in input {
            switch item["type"] as? String {
            case "message":
                guard ["user", "developer", "assistant"].contains(item["role"] as? String ?? ""),
                    textOnly(item["content"])
                else { return nil }
            case "function_call_output", "custom_tool_call_output":
                guard textOnly(item["output"]) else { return nil }
            case "function_call", "custom_tool_call", "reasoning": break
            case "additional_tools":
                guard item["role"] as? String == "developer",
                    let tools = localTools(item["tools"], allowNamespace: true)
                else { return nil }
                item = item.filter { ["id", "type", "role"].contains($0.key) }
                item["tools"] = tools
            default: return nil
            }
            history.append(item)
        }
        var payload = body.filter {
            ["instructions", "tool_choice", "parallel_tool_calls", "reasoning", "text"].contains($0.key)
        }
        if let tools = body["tools"], !(tools is NSNull) {
            guard let local = localTools(tools, allowNamespace: true) else { return nil }
            payload["tools"] = local
        }
        if (body["include"] as? [String])?.contains("reasoning.encrypted_content") == true {
            payload["include"] = ["reasoning.encrypted_content"]
        }
        payload["model"] = selected
        payload["stream"] = true
        payload["store"] = false
        payload["input"] = history
        return try JSONSerialization.data(withJSONObject: payload)
    }

    private static func localTools(_ value: Any?, allowNamespace: Bool) -> [[String: Any]]? {
        guard let specs = value as? [[String: Any]] else { return nil }
        var tools: [[String: Any]] = []
        for spec in specs {
            switch spec["type"] as? String {
            case "namespace" where allowNamespace:
                guard let children = localTools(spec["tools"], allowNamespace: false) else { return nil }
                var namespace = spec.filter { ["type", "name", "description"].contains($0.key) }
                namespace["tools"] = children
                tools.append(namespace)
            case "function", "custom":
                tools.append(
                    spec.filter { ["type", "name", "description", "parameters", "strict", "format"].contains($0.key) })
            default: return nil
            }
        }
        return tools
    }

    private static func textOnly(_ value: Any?) -> Bool {
        if value is String { return true }
        guard let parts = value as? [[String: Any]] else { return false }
        return parts.allSatisfy { ["input_text", "output_text", "refusal"].contains($0["type"] as? String ?? "") }
    }
}
