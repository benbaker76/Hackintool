//
//  Kexts.swift
//  Hackintool
//
//  Locating loaded kernel extensions.
//

import Cocoa
import IOKit.kext

enum Kexts {
	/// The on-disk location of a loaded kext, from its bundle identifier.
	static func url(forBundleIdentifier bundleID: String) -> URL? {
		return KextManagerCreateURLForBundleIdentifier(kCFAllocatorDefault, bundleID as CFString)?.takeRetainedValue() as URL?
	}

	/// Whether a kext is loaded, including one the bootloader injected.
	static func isLoaded(_ bundleID: String) -> Bool {
		guard let info = KextManagerCopyLoadedKextInfo([bundleID] as CFArray, ["CFBundleIdentifier"] as CFArray)?.takeRetainedValue() as? [String: Any] else { return false }
		return info[bundleID] != nil
	}

	/// The kext that defines an I/O Kit class, for objects a driver creates itself, which
	/// don't carry the CFBundleIdentifier of a matched personality.
	static func bundleIdentifier(forClass className: String) -> String? {
		return IOObjectCopyBundleIdentifierForClass(className as CFString)?.takeRetainedValue() as String?
	}

	/// Reveals a kext in Finder. Returns false if it can't be found.
	@discardableResult
	static func reveal(bundleIdentifier bundleID: String?) -> Bool {
		guard let bundleID = bundleID, let url = url(forBundleIdentifier: bundleID) else {
			NSSound.beep()
			return false
		}
		NSWorkspace.shared.activateFileViewerSelecting([url])
		return true
	}
}
