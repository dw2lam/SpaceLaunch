import Foundation

/// Every tool of every MCP server in mcp.json, as `mcp_<server>_<tool>` (sorted, so the tool list
/// stays byte-stable for prompt caching once the servers have connected).
final class MCPTools: ToolProvider {
    private let manager: MCPManager
    init(manager: MCPManager = .shared) { self.manager = manager }

    var toolDefinitions: [JSON] { manager.definitions }

    func handles(name: String, toolset: String?) -> Bool {
        toolset == nil && name.hasPrefix("mcp_") && manager.hasTool(name)
    }

    func run(name: String, input: JSON) async throws -> ToolOutput {
        try await manager.call(name, input: input)
    }
}
