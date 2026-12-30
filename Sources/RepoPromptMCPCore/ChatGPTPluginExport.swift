import Darwin
import Foundation
import RepoPromptDomainRuntime
import RepoPromptShared

/// Offline export for people who install a local marketplace manually. The
/// packaged helper knows which app it belongs to even through a CLI symlink.
package enum ChatGPTPluginExport {
    package static func run(arguments: [String]) -> Int32 {
        guard let destination = arguments.first, !destination.isEmpty, !destination.hasPrefix("-"),
              arguments.count == 1 || (arguments.count == 2 && arguments.last == "--release")
        else {
            fputs("Usage: \(cliDisplayCommand()) --export-chatgpt-plugin <new-directory> [--release]\n", stderr)
            return 2
        }

        do {
            var buffer = [CChar](repeating: 0, count: 4096)
            let bytes = proc_pidpath(getpid(), &buffer, UInt32(buffer.count))
            guard bytes > 0 else { throw ChatGPTPluginPackage.Failure.invalidSource }
            let helper = URL(fileURLWithPath: String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self))
            let templates = helper.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/ChatGPT")
            let plugin = try export(
                to: URL(fileURLWithPath: destination, isDirectory: true),
                templates: templates, helper: helper, forRelease: arguments.count == 2
            )
            print("Exported \(plugin.pluginID) \(plugin.version) to \(destination)")
            return 0
        } catch {
            fputs("ChatGPT plugin export failed. \(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    static func export(to destination: URL, templates: URL, helper: URL, forRelease: Bool) throws -> ChatGPTPluginPackage {
        let command = forRelease ? "/Applications/RepoPrompt CE.app/Contents/MacOS/repoprompt-mcp" : helper.path
        let plugin = try ChatGPTPluginPackage(
            templates: templates, server: .init(command: command, args: ["--backend", "app"]),
            flavor: forRelease ? .release : MCPFilesystemIdentity.current.buildFlavor
        )
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try plugin.publish(at: destination.resolvingSymlinksInPath())
        return plugin
    }
}
