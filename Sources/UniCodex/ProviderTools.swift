import CryptoKit
import Foundation

struct ProviderFunction {
    let name: String
    let namespace: String?
    let custom: Bool

    var wireName: String {
        if namespace == nil, name.range(of: #"^[A-Za-z_][A-Za-z0-9_-]{0,63}$"#, options: .regularExpression) != nil {
            return name
        }
        let digest = SHA256.hash(data: Data(((namespace ?? "") + "/" + name).utf8))
        let hash = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        let label = name.replacingOccurrences(of: #"[^A-Za-z0-9_]"#, with: "_", options: .regularExpression)
        return "fn_" + hash + "_" + label.prefix(40)
    }
}

struct ProviderTools {
    let functions: [String: ProviderFunction]
    let declarations: [RPCObject]

    init(_ request: RPCObject) {
        let input = request["input"] as? [RPCObject] ?? []
        let additional = input.filter { $0["type"] as? String == "additional_tools" }
            .flatMap { $0["tools"] as? [RPCObject] ?? [] }
        let definitions = (request["tools"] as? [RPCObject] ?? []) + additional
        var functions: [String: ProviderFunction] = [:]
        var declarations: [RPCObject] = []
        for tool in definitions {
            let namespace = tool["type"] as? String == "namespace" ? tool["name"] as? String : nil
            for entry in (namespace == nil ? [tool] : (tool["tools"] as? [RPCObject] ?? [])) {
                let type = entry["type"] as? String ?? "function"
                guard type == "function" || type == "custom", let name = entry["name"] as? String else { continue }
                let function = ProviderFunction(name: name, namespace: namespace, custom: type == "custom")
                let wireName = function.wireName
                guard functions[wireName] == nil else { continue }
                functions[wireName] = function
                let description = entry["description"] as? String ?? name
                var declaration: RPCObject = ["name": wireName, "description": description]
                if function.custom {
                    let grammar = (entry["format"] as? RPCObject)?["definition"] as? String
                    declaration["parameters"] =
                        [
                            "type": "object",
                            "properties": ["input": ["type": "string", "description": grammar ?? description]],
                            "required": ["input"],
                        ] as RPCObject
                } else if var schema = entry["parameters"] as? RPCObject {
                    schema.removeValue(forKey: "$schema")
                    declaration["parameters"] = schema
                } else {
                    declaration["parameters"] = ["type": "object", "properties": RPCObject()] as RPCObject
                }
                declarations.append(declaration)
            }
        }
        self.functions = functions

        self.declarations = declarations
    }
}
