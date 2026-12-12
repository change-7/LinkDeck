"""Measure LinkDeck manifest discovery on synthetic Mac bundles, without launching apps."""
import json
import plistlib
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SIZES = (1, 7, 20, 50, 100)
TOOLS = 20

# Compile the production manifest loader and discover() in isolation. There are
# no buttons in this experiment, so only their type signature is needed.
SWIFT = r"""
struct LinkDeckMCPButton {
    enum Kind { case app, appFolder }
    let action: (kind: Kind, value: String)
}

@main
struct Benchmark {
    @MainActor static func main() throws {
        let args = CommandLine.arguments
        let root = URL(fileURLWithPath: args[1]).resolvingSymlinksInPath()

        let target = "linkdeck_app_sample0__item_0"
        let count = 100
        print("apps,full_p50_ms,full_p95_ms,index_load_p50_ms,index_load_p95_ms")
        for n in args.dropFirst(2).compactMap({Int($0)}) {
            let paths = Dictionary(uniqueKeysWithValues: (0..<n).map {
                ("org.example.linkdeck.sample\($0)", root.appendingPathComponent("Sample\($0).app").path)
            })
            let prefs = UserDefaults(suiteName: UUID().uuidString)!
            prefs.register(defaults: ["linkdeck.api-app-paths": paths])
            let apps = RegisteredAppAPI.discover(buttons: [], preferences: prefs)
            guard apps.count == n else {
                _ = try RegisteredAppAPI.load(appURL: root.appendingPathComponent("Sample0.app"))
                fatalError("Loaded \(apps.count) of \(n) fixtures")
            }
            UserDefaults.standard.register(defaults: Dictionary(uniqueKeysWithValues: apps.map {
                ("linkdeck.app-api." + $0.bundleID, $0.approvalKey)
            }))
            let cache = AppAPICatalogCache(lifetime: .seconds(600)) {
                $0.isCurrentRegistration(preferences: prefs)
            }
            let revision = UUID()
            let initial = cache.resolve(tool: nil, pagesRevision: revision) { apps }
            var full = [Double](), indexed = [Double]()
            for i in 0..<(count + 5) {
                let begin = DispatchTime.now().uptimeNanoseconds
                let all = RegisteredAppAPI.discover(buttons: [], preferences: prefs)
                let hit = all.filter { target.hasPrefix($0.manifest.prefix) }
                let mid = DispatchTime.now().uptimeNanoseconds
                let snapshot = cache.resolve(tool: target, pagesRevision: revision) {
                    fatalError("Unexpected full scan during a cached call")
                }
                let expected = snapshot.target(target)!
                let end = DispatchTime.now().uptimeNanoseconds
                precondition(snapshot === initial && all.count == n && hit.count == 1
                             && hit.first?.approvalKey == expected.approvalKey)
                if i >= 5 {
                    full.append(Double(mid - begin) / 1e6)
                    indexed.append(Double(end - mid) / 1e6)
                }
            }
            print(([String(n)] + [full, indexed].flatMap { samples in
                [49, 94].map { String(format: "%.3f", samples.sorted()[$0]) }
            }).joined(separator: ","))
        }
    }
}
"""


def fixture(root, i):
    contents = root / f"Sample{i}.app" / "Contents"
    (contents / "Resources").mkdir(parents=True)
    (contents / "MacOS").mkdir()
    executable = contents / "MacOS" / "Sample"
    executable.write_text("#!/bin/sh\nexit 1\n")
    executable.chmod(0o700)
    (contents / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": f"org.example.linkdeck.sample{i}",
        "CFBundleExecutable": "Sample", "CFBundlePackageType": "APPL",
    }))
    (contents / "Resources" / "linkdeck.json").write_text(json.dumps({
        "schemaVersion": 1, "id": f"sample{i}", "name": f"Sample {i}",
        "transport": "mcp_stdio", "arguments": ["--mcp"],
        "tools": [f"item_{t}" for t in range(TOOLS)],
    }))


def main():
    source = (ROOT / "Native/Services/AppAPIManifest.swift").read_text()
    loader, separator, _ = source.partition("@MainActor\nfinal class AppAPIMCPBridge")
    if not separator:
        raise RuntimeError("Update the loader boundary for AppAPIManifest.swift")
    with tempfile.TemporaryDirectory(prefix="linkdeck-benchmark-") as temp:
        work = Path(temp)
        for i in range(max(SIZES)):
            fixture(work, i)
        swift = work / "Benchmark.swift"
        binary = work / "benchmark"
        catalog = (ROOT / "Native/Services/AppAPICatalog.swift").read_text()
        swift.write_text(loader + catalog + SWIFT)
        subprocess.run(["swiftc", "-swift-version", "6", "-O", "-parse-as-library", "-module-cache-path",
                        str(work / "modules"), str(swift), "-o", str(binary)], check=True)
        subprocess.run([str(binary), str(work), *map(str, SIZES)], check=True)


if __name__ == "__main__":
    main()
