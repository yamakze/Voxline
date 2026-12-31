import Foundation
import SwiftParser
import SwiftSyntax

private struct PackageManifest: Decodable {
    struct Target: Decodable {
        struct Dependency: Decodable {
            private enum CodingKeys: String, CodingKey { case byName, target, product }
            let module: String

            init(from decoder: Decoder) throws {
                let entry = try decoder.container(keyedBy: CodingKeys.self)
                guard let kind = entry.allKeys.first else {
                    throw DecodingError.dataCorrupted(.init(
                        codingPath: decoder.codingPath, debugDescription: "Unknown SwiftPM dependency kind"
                    ))
                }
                var details = try entry.nestedUnkeyedContainer(forKey: kind)
                module = try details.decode(String.self)
            }
        }

        let name: String
        let path: String?
        let dependencies: [Dependency]
    }

    let targets: [Target]
}

private final class ImportCheck: SyntaxVisitor {
    private static let appModules: Set = ["SwiftUI", "AppKit", "UIKit", "AVKit", "Sparkle", "VoxlineApp"]
    private static let coreModules: Set = ["Foundation", "Swift"]

    private let file: URL
    private let target: PackageManifest.Target
    private let undeclaredModules: Set<String>
    private let locations: SourceLocationConverter
    private(set) var violations: [String] = []

    init(file: URL, target: PackageManifest.Target, undeclaredModules: Set<String>, tree: SourceFileSyntax) {
        self.file = file
        self.target = target
        self.undeclaredModules = undeclaredModules
        self.locations = SourceLocationConverter(fileName: file.path, tree: tree)
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: ImportDeclSyntax) -> SyntaxVisitorContinueKind {
        guard let module = node.path.first?.name.text else { return .skipChildren }
        let line = locations.location(for: node.positionAfterSkippingLeadingTrivia).line
        if undeclaredModules.contains(module)
            || (target.name == "VoxlineCore" && !Self.coreModules.contains(module))
            || (target.name != "VoxlineApp" && Self.appModules.contains(module))
            || (target.name != "VoxlineWhisperKit" && module == "WhisperKit")
            || (target.name != "VoxlineTinyASR" && module == "CTinyASR") {
            violations.append("\(file.path):\(line): error: \(target.name) cannot import \(module)")
        } else if module == "WhisperKit" || module == "CTinyASR",
                  !node.modifiers.contains(where: { ["internal", "fileprivate", "private"].contains($0.name.text) }) {
            violations.append("\(file.path):\(line): error: use internal import \(module) to keep SDK types out of public API")
        }
        return .skipChildren
    }
}

private let manifest = try JSONDecoder().decode(PackageManifest.self, from: FileHandle.standardInput.readDataToEndOfFile())
let modules = Set(manifest.targets.map(\.name))
var hasViolations = false
for target in manifest.targets {
    guard let sourcePath = target.path, sourcePath.hasPrefix("Sources/Voxline/") else { continue }
    let layer = URL(filePath: sourcePath, directoryHint: .isDirectory)
    let undeclaredModules = modules.subtracting(target.dependencies.map(\.module))
    for path in try FileManager.default.subpathsOfDirectory(atPath: layer.path).sorted() where path.hasSuffix(".swift") {
        let file = layer.appending(path: path)
        let tree = Parser.parse(source: try String(contentsOf: file, encoding: .utf8))
        let check = ImportCheck(file: file, target: target, undeclaredModules: undeclaredModules, tree: tree)
        check.walk(tree)
        for violation in check.violations {
            FileHandle.standardError.write(Data((violation + "\n").utf8))
        }
        hasViolations = hasViolations || !check.violations.isEmpty
    }
}
if hasViolations { exit(EXIT_FAILURE) }
