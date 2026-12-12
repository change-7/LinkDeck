import Foundation

/// Adapt the external HTTP protocol only. Child apps keep their own stdio revision.
struct LinkDeckMCPTransport {
    typealias Response = (status: Int, body: Data)
    let modern: Bool
    let rejection: Response?

    init(headers: [String: String], request: [String: Any]?) {
        let version = headers["mcp-protocol-version"]
        let params = request?["params"] as? [String: Any]
        let meta = params?["_meta"] as? [String: Any]
        let declared = meta?["io.modelcontextprotocol/protocolVersion"] as? String
        let method = request?["method"] as? String
        modern = version == LinkDeckMCPHandler.modernVersion || declared != nil
        func error(_ code: Int, _ message: String, data: [String: Any]? = nil) -> Response {
            var error: [String: Any] = ["code": code, "message": message]
            error["data"] = data
            let rpc: [String: Any] = ["jsonrpc": "2.0", "id": request?["id"] ?? NSNull(), "error": error]
            return (400, (try? JSONSerialization.data(withJSONObject: rpc)) ?? Data())
        }
        if let version, !LinkDeckMCPHandler.protocolVersions.contains(version) {
            rejection = error(-32022, "Unsupported protocol version",
                              data: ["requested": version, "supported": LinkDeckMCPHandler.protocolVersions])
            return
        }
        guard modern else { rejection = nil; return }
        guard declared != nil, meta?["io.modelcontextprotocol/clientCapabilities"] is [String: Any] else {
            rejection = error(-32602, "Missing MCP request metadata")
            return
        }
        guard let method, version == LinkDeckMCPHandler.modernVersion, declared == version,
              headers["mcp-method"] == method else {
            rejection = error(-32020, "MCP method or version header mismatch")
            return
        }
        if ["tools/call", "prompts/get", "resources/read"].contains(method) {
            guard let name = params?[method == "resources/read" ? "uri" : "name"] as? String,
                  let header = headers["mcp-name"], Self.decodeName(header) == name else {
                rejection = error(-32020, "MCP name header mismatch")
                return
            }
        }
        rejection = nil
    }

    private static func decodeName(_ value: String) -> String? {
        guard value.hasPrefix("=?base64?"), value.hasSuffix("?=") else { return value }
        guard let data = Data(base64Encoded: String(value.dropFirst(9).dropLast(2))) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func response(_ reply: Response) -> Response {
        guard modern, reply.status == 200,
              var rpc = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any] else { return reply }
        if let error = rpc["error"] as? [String: Any] {
            return (error["code"] as? Int == -32601 ? 404 : 400, reply.body)
        }
        guard var result = rpc["result"] as? [String: Any], result["resultType"] == nil else { return reply }
        result["resultType"] = "complete"
        rpc["result"] = result
        return (200, (try? JSONSerialization.data(withJSONObject: rpc)) ?? reply.body)
    }
}
