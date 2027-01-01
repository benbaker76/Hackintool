//
//  KextCatalog.swift
//  Hackintool
//
//  The bundled list of well-known Hackintosh kexts (Resources/Kexts/kexts.plist),
//  their loaded versions, and the latest source and release versions online.
//

import Foundation

final class KextEntry {
	let name: String
	let bundleID: String?
	let description: String
	let projectURL: String
	/// An explicit .xcodeproj URL when the project isn't at <repo>/<Name>.xcodeproj.
	let projectFileURL: String?
	let scheme: String?
	/// A shell snippet to run after cloning; $(OUTPUT_PATH) is the clone.
	let preBuildBash: String?
	/// "Lilu" for Lilu plugins.
	let type: String?
	/// The kext that replaces this one, if it's obsolete.
	let superseder: String?
	/// The release tags aren't kext versions (jzrodriguez98's itlwm is tagged 1.9.x for
	/// AirportItlwm 2.4.1), so the status compares against the project version instead.
	let ignoresReleaseVersion: Bool

	var installedVersion: String?
	/// CURRENT_PROJECT_VERSION / MODULE_VERSION from the project on GitHub.
	var currentVersion: String?
	var downloadVersion: String?
	var downloadURL: URL?
	/// The last release lookup failed, so the status can't fall back to the project version:
	/// acidanthera bumps it right after each release, so it's ahead of the latest release.
	var releaseLookupFailed = false

	init(dictionary: [String: Any]) {
		name = dictionary["Name"] as? String ?? "?"
		bundleID = dictionary["BundleID"] as? String
		description = dictionary["Description"] as? String ?? ""
		projectURL = dictionary["ProjectUrl"] as? String ?? ""
		projectFileURL = dictionary["ProjectFileUrl"] as? String
		scheme = dictionary["Scheme"] as? String
		preBuildBash = dictionary["PreBuildBash"] as? String
		type = dictionary["Type"] as? String
		superseder = (dictionary["Superseder"] as? String).flatMap { $0.isEmpty ? nil : $0 }
		ignoresReleaseVersion = dictionary["IgnoreReleaseVersion"] as? Bool ?? false
		downloadURL = (dictionary["DownloadUrl"] as? String).flatMap(URL.init(string:))
	}

	var isLilu: Bool { return name == "Lilu" }
	var isLiluPlugin: Bool { return type == "Lilu" }
	var isAcidanthera: Bool { return projectURL.contains("acidanthera") }
	var repository: (owner: String, repository: String)? { return GitHub.repository(from: projectURL) }

	var projectFileName: String {
		if let url = projectFileURL.flatMap(URL.init(string:)) {
			return url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
		}
		return baseName + ".xcodeproj"
	}

	/// The name without a "(…)" note, which tells a fork from upstream: "AirportItlwm (jzrodriguez98)"
	/// → "AirportItlwm". Release zips and project files go by this name.
	var baseName: String {
		guard let open = name.firstIndex(of: "(") else { return name }
		return name[..<open].trimmingCharacters(in: .whitespaces)
	}
}

enum KextCatalog {
	static func load() -> [KextEntry] {
		guard let url = Bundle.main.url(forResource: "kexts", withExtension: "plist", subdirectory: "Kexts"),
		      let array = NSArray(contentsOf: url) as? [[String: Any]] else { return [] }
		let loaded = loadedKextVersions()
		return array.map(KextEntry.init(dictionary:))
			.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
			.map { entry in
				entry.installedVersion = loaded[(entry.bundleID ?? entry.baseName).lowercased()]
				#if DEBUG
				if SampleData.isEnabled, entry.installedVersion != nil {
					entry.downloadVersion = SampleData.latestKextVersions[entry.name.lowercased()] ?? entry.installedVersion
				}
				#endif
				return entry
			}
	}

	/// Loaded kext versions keyed by the last component of the bundle ID, lowercased
	/// ("as.vit9696.lilu" → "lilu"), as the original app matched them, and by the whole bundle ID,
	/// for entries whose BundleID tells a fork from upstream ("org.forbiddenitlwm.IntelBTPatcher").
	static func loadedKextVersions() -> [String: String] {
		#if DEBUG
		if SampleData.isEnabled { return SampleData.loadedKextVersions }
		#endif
		var versions: [String: String] = [:]
		// kmutil replaced kextstat on macOS 11; kextstat still works but warns.
		guard let output = Shell.output("/usr/sbin/kextstat", ["-l"]) else { return versions }
		for line in output.split(separator: "\n") {
			let fields = line.split(separator: " ", omittingEmptySubsequences: true)
			guard fields.count >= 7 else { continue }
			let bundleID = fields[5].split(separator: ".").filter { $0 != "kext" }
			guard let name = bundleID.last else { continue }
			let version = fields[6].trimmingCharacters(in: CharacterSet(charactersIn: "()"))
			versions[name.lowercased()] = version
			versions[fields[5].lowercased()] = version
		}
		return versions
	}

	/// Fills in the latest release and project versions for each entry; `progress` runs on the main
	/// queue, and so does `completion`, with the error that stopped the release lookups, if any.
	static func checkVersions(_ entries: [KextEntry], progress: @escaping (Int) -> Void,
	                          completion: @escaping (GitHub.LookupError?) -> Void) {
		DispatchQueue.global(qos: .userInitiated).async {
			var lookupError: GitHub.LookupError?
			for (index, entry) in entries.enumerated() {
				if let repository = entry.repository {
					entry.releaseLookupFailed = false
					if case .rateLimited? = lookupError {
						// Every further request would fail too, and would only push the reset back.
						entry.releaseLookupFailed = true
					} else {
						let semaphore = DispatchSemaphore(value: 0)
						// Called back off the main queue so this loop can wait for it.
						GitHub.fetchLatestRelease(owner: repository.owner, repository: repository.repository, queue: nil) { result in
							switch result {
							case .success(let release):
								if let release = release, let asset = releaseAsset(for: entry, in: release.assets) {
									entry.downloadURL = asset.downloadURL
									entry.downloadVersion = release.version
								}
							case .failure(let error):
								entry.releaseLookupFailed = true
								lookupError = error
							}
							semaphore.signal()
						}
						semaphore.wait()
					}
				}
				entry.currentVersion = projectVersion(for: entry)
				DispatchQueue.main.async { progress(index) }
			}
			DispatchQueue.main.async { completion(lookupError) }
		}
	}

	/// The zip to download for an entry. When a repository ships several kexts (itlwm and
	/// AirportItlwm), only the zips named after this one count; when those are built per macOS
	/// version (AirportItlwm_..._Sonoma14.4.kext.zip), the build for the newest macOS that isn't
	/// newer than this one, or the newest build when this macOS is newer than all of them.
	static func releaseAsset(for entry: KextEntry, in assets: [GitHub.Asset]) -> GitHub.Asset? {
		var zips = assets.filter { $0.name.lowercased().hasSuffix(".zip") }
		// jzrodriguez98's itlwm publishes Debug and Release builds for each macOS.
		let releases = zips.filter { !$0.name.uppercased().contains("DEBUG") }
		if !releases.isEmpty {
			zips = releases
		}
		let name = entry.baseName.lowercased()
		let named = zips.filter { asset in ["_", "-", "."].contains { asset.name.lowercased().hasPrefix(name + $0) } }
		if !named.isEmpty {
			zips = named
		}
		let builds = zips.compactMap { asset in macOSVersion(of: asset.name).map { (asset, $0) } }
		if !builds.isEmpty {
			let running = ProcessInfo.processInfo.operatingSystemVersion
			let current = [running.majorVersion, running.minorVersion]
			let sorted = builds.sorted { $0.1.lexicographicallyPrecedes($1.1) }
			return (sorted.last { !current.lexicographicallyPrecedes($0.1) } ?? sorted.last)?.0
		}
		// acidanthera publishes -DEBUG.zip before -RELEASE.zip; take the release build.
		return zips.first { $0.name.uppercased().contains("RELEASE") }
			?? zips.first { !$0.name.uppercased().contains("DEBUG") }
			?? zips.first
			?? assets.first
	}

	/// The macOS a per-version build is for, from the last "_" or "-" part of its name that names
	/// one: "BigSur" → [11, 0], "Sonoma14.4" → [14, 4], "AirportItlwm-Tahoe-Release" → [26, 0].
	private static func macOSVersion(of assetName: String) -> [Int]? {
		let releases: [(name: String, version: [Int])] = [
			("HighSierra", [10, 13]), ("Mojave", [10, 14]), ("Catalina", [10, 15]), ("BigSur", [11, 0]),
			("Monterey", [12, 0]), ("Ventura", [13, 0]), ("Sonoma", [14, 0]), ("Sequoia", [15, 0]), ("Tahoe", [26, 0]),
		]
		var base = assetName
		for suffix in [".zip", ".kext"] where base.lowercased().hasSuffix(suffix) {
			base = String(base.dropLast(suffix.count))
		}
		let parts = base.split(whereSeparator: { $0 == "_" || $0 == "-" })
		guard let last = parts.last(where: { part in releases.contains { part.hasPrefix($0.name) } }),
		      let release = releases.first(where: { last.hasPrefix($0.name) }) else { return nil }
		let number = last.dropFirst(release.name.count).split(separator: ".").compactMap { Int($0) }
		guard !number.isEmpty else { return release.version }
		return number.count == 1 ? number + [0] : Array(number.prefix(2))
	}

	/// Reads the version from the project's project.pbxproj on GitHub (or SourceForge), or on
	/// GitHub from the .xcconfig its build settings come from, or from <Name>/Info.plist for a
	/// project built without Xcode.
	private static func projectVersion(for entry: KextEntry) -> String? {
		var candidates: [URL] = []
		var base: String?
		if let projectFileURL = entry.projectFileURL.flatMap(URL.init(string:)) {
			candidates.append(projectFileURL.appendingPathComponent("project.pbxproj"))
		} else if let (owner, repository) = entry.repository {
			base = "https://raw.githubusercontent.com/\(owner)/\(repository)/HEAD/"
			candidates += [
				"\(entry.baseName).xcodeproj/project.pbxproj",
				"\(entry.baseName)/\(entry.baseName).xcodeproj/project.pbxproj",
			].compactMap { URL(string: base! + $0) }
		} else if entry.projectURL.contains("sourceforge.net") {
			candidates += [URL(string: "\(entry.projectURL)/code/HEAD/tree/\(entry.name)/\(entry.name).xcodeproj/project.pbxproj?format=raw")].compactMap { $0 }
		}
		var hasProject = false
		for url in candidates {
			guard let data = try? Data(contentsOf: url) else { continue }
			hasProject = true
			if let version = version(fromProjectFile: data) {
				return version
			}
			// SimpleBCM sets MODULE_VERSION in Config/Kernel.xcconfig.
			if let base = base {
				for path in configurationFiles(inProjectFile: data) {
					if let url = URL(string: base + path), let text = try? String(contentsOf: url, encoding: .utf8),
					   let version = version(fromConfigurationFile: text) {
						return version
					}
				}
			}
		}
		// IOAudioHDA is built by a script and keeps its version in Info.plist. A project's Info.plist
		// is left alone: NativeDisplayBrightness's says 1.0 for release 0.0.5.
		if let base = base, !hasProject {
			for path in ["\(entry.baseName)/Info.plist", "Info.plist"] {
				guard let url = URL(string: base + path), let data = try? Data(contentsOf: url),
				      let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
				      let version = plist["CFBundleShortVersionString"] as? String, !version.contains("$") else { continue }
				return version
			}
		}
		return nil
	}

	/// Repository paths of the .xcconfig files a project's build configurations are based on.
	static func configurationFiles(inProjectFile data: Data) -> [String] {
		guard let project = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
		      let objects = project["objects"] as? [String: [String: Any]] else { return [] }
		let references = Set(objects.values.compactMap { $0["baseConfigurationReference"] as? String })
		return references.compactMap { objects[$0]?["path"] as? String }.sorted()
	}

	/// CURRENT_PROJECT_VERSION or MODULE_VERSION from an .xcconfig's "KEY = value" lines.
	static func version(fromConfigurationFile text: String) -> String? {
		for key in ["CURRENT_PROJECT_VERSION", "MODULE_VERSION"] {
			for line in text.split(separator: "\n") {
				let setting = line.components(separatedBy: "//")[0]
				let parts = setting.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
				if parts.count == 2, parts[0] == key, !parts[1].isEmpty, !parts[1].contains("$") {
					return parts[1]
				}
			}
		}
		return nil
	}

	static func version(fromProjectFile data: Data) -> String? {
		guard let project = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
		      let objects = project["objects"] as? [String: [String: Any]] else { return nil }
		// Configurations can disagree (USBInjectAll has CURRENT_PROJECT_VERSION 1, Xcode's default, and
		// MODULE_VERSION 0.7.7 and 0.8.1 for different targets), and objects come in no particular
		// order, so skip the default and take the most common value.
		let settings = objects.values.compactMap { $0["buildSettings"] as? [String: Any] }
		for key in ["CURRENT_PROJECT_VERSION", "MODULE_VERSION"] {
			let versions = settings.compactMap { $0[key] as? String }.filter { !$0.isEmpty && $0 != "1" && !$0.contains("$") }
			if let version = mostCommon(versions) {
				return version
			}
		}
		return nil
	}

	/// The most frequent string, ties going to the first in sorted order, so the answer is stable.
	private static func mostCommon(_ values: [String]) -> String? {
		let counts = Dictionary(values.map { ($0, 1) }, uniquingKeysWith: +)
		return counts.keys.sorted().max { counts[$0]! < counts[$1]! }
	}
}

/// Downloading release zips and building kexts from source, reporting output as it goes.
final class KextJobs {
	typealias Output = (_ text: String, _ isError: Bool) -> Void

	private let output: Output
	private let progress: (Double) -> Void

	init(output: @escaping Output, progress: @escaping (Double) -> Void) {
		self.output = output
		self.progress = progress
	}

	private func log(_ text: String) {
		DispatchQueue.main.async { self.output(text, false) }
	}

	@discardableResult
	private func run(_ launchPath: String, _ arguments: [String], in directory: String = "/") -> Int32 {
		log("$ \((launchPath as NSString).lastPathComponent) \(arguments.joined(separator: " "))\n")
		return Shell.runStreaming(launchPath, arguments, currentDirectory: directory, output: output)
	}

	/// Downloads each entry's release zip and unzips it into Desktop/Hackintool_Kexts.
	func download(_ entries: [KextEntry], completion: @escaping (URL) -> Void) {
		let destination = KextJobs.desktop.appendingPathComponent("Hackintool_Kexts")
		DispatchQueue.global(qos: .userInitiated).async {
			try? FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
			for (index, entry) in entries.enumerated() {
				guard let url = entry.downloadURL else {
					self.log(L("No download available for %@. Check versions first.", entry.name) + "\n")
					continue
				}
				self.log(L("Downloading %@", url.lastPathComponent) + "\n")
				let zip = FileManager.default.temporaryDirectory.appendingPathComponent(url.lastPathComponent)
				if let data = try? Data(contentsOf: url), (try? data.write(to: zip)) != nil {
					self.run("/usr/bin/unzip", ["-q", "-o", zip.path, "-d", destination.path])
					try? FileManager.default.removeItem(at: zip)
				} else {
					DispatchQueue.main.async { self.output(L("Couldn't download %@", url.absoluteString) + "\n", true) }
				}
				DispatchQueue.main.async { self.progress(Double(index + 1) / Double(entries.count)) }
			}
			DispatchQueue.main.async { completion(destination) }
		}
	}

	/// Clones and builds each entry (Debug and Release) into Desktop/Hackintool_Build.
	/// Lilu is always built first because its plugins link against it.
	func build(_ entries: [KextEntry], lilu: KextEntry?, completion: @escaping (URL) -> Void) {
		let buildURL = KextJobs.desktop.appendingPathComponent("Hackintool_Build")
		let debugURL = buildURL.appendingPathComponent("Debug")
		let releaseURL = buildURL.appendingPathComponent("Release")
		let targets = entries.filter { !$0.isLilu && $0.repository != nil && $0.superseder == nil }

		DispatchQueue.global(qos: .userInitiated).async {
			let fileManager = FileManager.default
			[debugURL, releaseURL].forEach { try? fileManager.createDirectory(at: $0, withIntermediateDirectories: true) }
			// Lets Xcode's "clean" remove the folder's contents.
			self.run("/usr/bin/xattr", ["-w", "-r", "com.apple.xcode.CreatedByBuildSystem", "true", buildURL.path])

			let temp = fileManager.temporaryDirectory.appendingPathComponent("Hackintool-Build-\(UUID().uuidString)")
			let sdk = temp.appendingPathComponent("MacKernelSDK")
			self.run("/usr/bin/git", ["clone", "--depth", "1", "https://github.com/acidanthera/MacKernelSDK.git", sdk.path])

			let all = (lilu.map { [$0] } ?? []) + targets
			for (index, entry) in all.enumerated() {
				self.build(entry, in: buildURL, sdk: sdk, temp: temp, debugURL: debugURL, releaseURL: releaseURL)
				DispatchQueue.main.async { self.progress(Double(index + 1) / Double(all.count)) }
			}
			try? fileManager.removeItem(at: temp)
			DispatchQueue.main.async { completion(buildURL) }
		}
	}

	private func build(_ entry: KextEntry, in buildURL: URL, sdk: URL, temp: URL, debugURL: URL, releaseURL: URL) {
		let fileManager = FileManager.default
		let source = buildURL.appendingPathComponent(entry.name)
		try? fileManager.removeItem(at: source)

		run("/usr/bin/git", ["clone", entry.projectURL, source.path])
		run("/usr/bin/git", ["submodule", "update", "--init", "--recursive"], in: source.path)
		if entry.isLilu || entry.isLiluPlugin || entry.isAcidanthera {
			run("/bin/cp", ["-r", sdk.path, source.path])
		}
		if entry.isLiluPlugin {
			let lilu = source.appendingPathComponent("Lilu.kext")
			try? fileManager.removeItem(at: lilu)
			try? fileManager.copyItem(at: debugURL.appendingPathComponent("Lilu.kext"), to: lilu)
		}
		if let script = entry.preBuildBash {
			run("/bin/bash", ["-c", script.replacingOccurrences(of: "$(OUTPUT_PATH)", with: source.path)], in: source.path)
		}

		for (configuration, destination) in [("Debug", debugURL), ("Release", releaseURL)] {
			let products = temp.appendingPathComponent(configuration)
			var arguments = ["-project", source.appendingPathComponent(entry.projectFileName).path,
			                 "-configuration", configuration, "clean", "build", "ARCHS=x86_64",
			                 "CONFIGURATION_BUILD_DIR=" + products.path]
			if entry.isLilu {
				arguments.append("WARNING_CFLAGS=-w")
			}
			if let scheme = entry.scheme {
				arguments += ["-scheme", scheme]
			}
			guard run("/usr/bin/xcodebuild", arguments) == 0 else {
				log(L("Building %@ failed. See the output above.", "\(entry.name) (\(configuration))") + "\n")
				continue
			}
			run("/bin/cp", ["-r", products.path + "/.", destination.path])
		}
	}

	/// Building needs the Xcode command line tools.
	static var hasDeveloperTools: Bool {
		return Shell.run("/usr/bin/xcode-select", ["-p"])?.succeeded ?? false
	}

	static var desktop: URL {
		return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
	}
}
