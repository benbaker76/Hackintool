//
//  IASLUpdater.swift
//  Hackintool
//
//  Checks GitHub releases for updated macOS `iasl` binaries at app launch
//  and stores the latest executable in Application Support, falling back
//  to the bundled `iasl` when offline.
//

import Foundation

enum IASLUpdater {
	private static let versionKey = "InstalledIASLVersion"
	private static let lastCheckKey = "LastIASLCheckTimestamp"

	/// Returns the updated `iasl` in Application Support if available, otherwise the bundled `iasl`.
	static var iaslURL: URL? {
		if let custom = installedIASLURL, FileManager.default.isExecutableFile(atPath: custom.path) {
			return custom
		}
		return bundledIASLURL
	}

	static var bundledIASLURL: URL? {
		return Bundle.main.url(forResource: "iasl", withExtension: nil, subdirectory: "Utilities")
	}

	private static var installedIASLURL: URL? {
		guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
			return nil
		}
		return appSupport
			.appendingPathComponent("Hackintool", isDirectory: true)
			.appendingPathComponent("Utilities", isDirectory: true)
			.appendingPathComponent("iasl")
	}

	/// Silently checks GitHub at launch (throttled to once every 12 hours unless `force` is true).
	static func updateInBackground(force: Bool = false, completion: ((Bool) -> Void)? = nil) {
		let now = Date().timeIntervalSince1970
		let lastCheck = UserDefaults.standard.double(forKey: lastCheckKey)
		if !force, installedIASLURL.map({ FileManager.default.isExecutableFile(atPath: $0.path) }) == true, (now - lastCheck) < 43_200 {
			completion?(false)
			return
		}
		UserDefaults.standard.set(now, forKey: lastCheckKey)

		GitHub.latestRelease(owner: "acidanthera", repository: "MaciASL", queue: .global(qos: .utility)) { release in
			guard let release = release,
			      let asset = release.assets.first(where: {
			          let lower = $0.name.lowercased()
			          return lower.contains("iasl") && (lower.contains("mac") || lower.contains("darwin")) && lower.hasSuffix(".zip")
			      }) else {
				GitHub.latestRelease(owner: "open-acpica", repository: "acpica", queue: .global(qos: .utility)) { acpicaRelease in
					guard let acpicaRelease = acpicaRelease,
					      let acpicaAsset = acpicaRelease.assets.first(where: {
					          let lower = $0.name.lowercased()
					          return lower.contains("iasl") && (lower.contains("mac") || lower.contains("darwin")) && lower.hasSuffix(".zip")
					      }) else {
						completion?(false)
						return
					}
					downloadAndInstall(asset: acpicaAsset, version: acpicaRelease.version, force: force, completion: completion)
				}
				return
			}
			downloadAndInstall(asset: asset, version: release.version, force: force, completion: completion)
		}
	}

	private static func downloadAndInstall(asset: GitHub.Asset, version: String, force: Bool, completion: ((Bool) -> Void)?) {
		let currentVersion = UserDefaults.standard.string(forKey: versionKey) ?? ""
		if !force,
		   let dest = installedIASLURL,
		   FileManager.default.isExecutableFile(atPath: dest.path),
		   !currentVersion.isEmpty,
		   !VersionNumber.isNewer(version, than: currentVersion) {
			completion?(false)
			return
		}

		URLSession.shared.downloadTask(with: asset.downloadURL) { tempZip, _, error in
			guard error == nil, let tempZip = tempZip, let dest = installedIASLURL else {
				completion?(false)
				return
			}
			let workDir = FileManager.default.temporaryDirectory.appendingPathComponent("IASLUpdate-\(UUID().uuidString)")
			defer { try? FileManager.default.removeItem(at: workDir) }

			do {
				try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
				let zipFile = workDir.appendingPathComponent(asset.name)
				try FileManager.default.moveItem(at: tempZip, to: zipFile)

				let unzipDir = workDir.appendingPathComponent("extracted")
				try FileManager.default.createDirectory(at: unzipDir, withIntermediateDirectories: true)
				_ = Shell.run("/usr/bin/ditto", ["-xk", zipFile.path, unzipDir.path])

				guard let extractedBinary = findExecutable(named: "iasl", in: unzipDir) else {
					completion?(false)
					return
				}

				let destDir = dest.deletingLastPathComponent()
				try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
				if FileManager.default.fileExists(atPath: dest.path) {
					try FileManager.default.removeItem(at: dest)
				}
				try FileManager.default.copyItem(at: extractedBinary, to: dest)
				try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dest.path)
				_ = Shell.run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", dest.path])

				UserDefaults.standard.set(version, forKey: versionKey)
				completion?(true)
			} catch {
				completion?(false)
			}
		}.resume()
	}

	private static func findExecutable(named name: String, in directory: URL) -> URL? {
		guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) else {
			return nil
		}
		for case let url as URL in enumerator where url.lastPathComponent == name {
			if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
				return url
			}
		}
		return nil
	}
}
