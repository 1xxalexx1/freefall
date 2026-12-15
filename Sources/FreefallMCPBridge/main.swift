import Foundation
import MCP

signal(SIGPIPE, SIG_IGN)
let code = await MCPBridge.run(arguments: Array(CommandLine.arguments.dropFirst()),
                               input: .standardInput, output: .standardOutput, errorOutput: .standardError)
exit(code)
