//
//  ACPIRename.swift
//  Hackintool
//
//  Swift port of corpnewt's ACPIRename (https://github.com/corpnewt/ACPIRename):
//  lists the DSDT's paths from an iasl -dl -l mixed listing and pads a rename
//  with surrounding AML bytes until it matches exactly one place in the table.
//

import Foundation

enum ACPIRename {
	enum ObjectKind: String {
		case scope = "Scope"
		case device = "Device"
		case method = "Method"
		case name = "Name"
		case processor = "Processor"
		case thermalZone = "ThermalZone"
		case powerResource = "PowerResource"

		var isRenameable: Bool {
			switch self {
			case .device, .method, .name, .processor, .thermalZone, .powerResource:
				return true
			case .scope:
				return false
			}
		}
	}

	struct Entry: Identifiable {
		let id: Int
		let path: String
		let kind: ObjectKind
		let rawName: String
		let name4: String
		let lineNumber: Int
		let amlOffset: Int?
	}

	struct PatchResult {
		let entry: Entry
		let newName4: String
		let find: Data
		let replace: Data
		let count: Int
		let skip: Int
		let isUnique: Bool
		let note: String

		var findHex: String {
			return find.map { String(format: "%02X", $0) }.joined()
		}

		var replaceHex: String {
			return replace.map { String(format: "%02X", $0) }.joined()
		}
	}

	struct Document {
		let sourceName: String
		let dslText: String
		let amlData: Data?
		let entries: [Entry]
	}

	static func normalizeNameSeg(_ raw: String) -> String? {
		let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
		guard !cleaned.isEmpty, cleaned.count <= 4 else { return nil }
		let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_")
		guard cleaned.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
		if let first = cleaned.first, first.isNumber { return nil }
		return cleaned.padding(toLength: 4, withPad: "_", startingAt: 0)
	}

	static func loadSystemDSDT() -> Result<Document, Error> {
		guard let expert = IORegistryEntry.firstService(matching: "AppleACPIPlatformExpert"),
		      let tables = expert.property("ACPI Tables") as? [String: Data],
		      let dsdtData = tables["DSDT"] else {
			return .failure(NSError(domain: "ACPIRename", code: 1, userInfo: [NSLocalizedDescriptionKey: L("No DSDT table found in IORegistry.")]))
		}
		return loadAMLData(dsdtData, sourceName: "System DSDT.aml")
	}

	static func loadFile(at url: URL) -> Result<Document, Error> {
		let ext = url.pathExtension.lowercased()
		if ext == "dsl" {
			do {
				let text = try String(contentsOf: url, encoding: .utf8)
				let entries = parseMixedListing(text, amlData: nil)
				return .success(Document(sourceName: url.lastPathComponent, dslText: text, amlData: nil, entries: entries))
			} catch {
				return .failure(error)
			}
		}
		do {
			let data = try Data(contentsOf: url)
			return loadAMLData(data, sourceName: url.lastPathComponent)
		} catch {
			return .failure(error)
		}
	}

	static func loadAMLData(_ data: Data, sourceName: String) -> Result<Document, Error> {
		guard let iasl = Bundle.main.url(forResource: "iasl", withExtension: nil, subdirectory: "Utilities") else {
			return .failure(NSError(domain: "ACPIRename", code: 2, userInfo: [NSLocalizedDescriptionKey: L("Bundled iasl compiler was not found.")]))
		}
		let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ACPIRename-\(UUID().uuidString)")
		do {
			try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
		} catch {
			return .failure(error)
		}
		defer { try? FileManager.default.removeItem(at: tempDir) }

		let amlURL = tempDir.appendingPathComponent("DSDT.aml")
		let dslURL = tempDir.appendingPathComponent("DSDT.dsl")
		do {
			try data.write(to: amlURL)
		} catch {
			return .failure(error)
		}

		_ = Shell.run(iasl.path, ["-dl", "-l", "-f", "DSDT.aml"], currentDirectory: tempDir.path)
		guard let dslText = try? String(contentsOf: dslURL, encoding: .utf8) else {
			return .failure(NSError(domain: "ACPIRename", code: 3, userInfo: [NSLocalizedDescriptionKey: L("Failed to disassemble DSDT with iasl.")]))
		}
		let entries = parseMixedListing(dslText, amlData: data)
		return .success(Document(sourceName: sourceName, dslText: dslText, amlData: data, entries: entries))
	}

	private static let hexLineRegex = try? NSRegularExpression(pattern: #"^\s*([0-9A-Fa-f]{4,}):\s*([0-9A-Fa-f]{2}(?:\s+[0-9A-Fa-f]{2})+)"#, options: [])
	private static let declRegex = try? NSRegularExpression(pattern: #"(?:^|\s)(Scope|Device|Method|Name|Processor|ThermalZone|PowerResource)\s*\(\s*([^,\)\s]+)"#, options: [])

	private static func parseHexLine(_ line: String) -> (address: Int, bytes: [UInt8])? {
		let nsLine = line as NSString
		guard let match = hexLineRegex?.firstMatch(in: line, options: [], range: NSRange(location: 0, length: nsLine.length)),
		      match.numberOfRanges >= 3 else { return nil }
		let addrStr = nsLine.substring(with: match.range(at: 1))
		let hexPart = nsLine.substring(with: match.range(at: 2))
		guard let address = Int(addrStr, radix: 16) else { return nil }
		let bytes = hexPart.split(whereSeparator: { $0.isWhitespace }).compactMap { UInt8($0, radix: 16) }
		return bytes.isEmpty ? nil : (address, bytes)
	}

	static func parseMixedListing(_ dsl: String, amlData: Data?) -> [Entry] {
		let lines = dsl.components(separatedBy: .newlines)
		var scopeStack: [(braceDepth: Int, path: [String])] = []
		var braceDepth = 0
		var pendingScopePath: [String]?
		var rawEntries: [(path: String, kind: ObjectKind, rawName: String, name4: String, lineIndex: Int)] = []
		var inBlockComment = false

		for (idx, rawLine) in lines.enumerated() {
			if parseHexLine(rawLine) != nil {
				continue
			}

			var line = rawLine
			if let slashRange = line.range(of: "//") {
				line = String(line[..<slashRange.lowerBound])
			}
			if inBlockComment {
				if let endRange = line.range(of: "*/") {
					line = String(line[endRange.upperBound...])
					inBlockComment = false
				} else {
					continue
				}
			}
			while let startRange = line.range(of: "/*") {
				if let endRange = line[startRange.upperBound...].range(of: "*/") {
					line.removeSubrange(startRange.lowerBound..<endRange.upperBound)
				} else {
					line = String(line[..<startRange.lowerBound])
					inBlockComment = true
					break
				}
			}

			let nsLine = line as NSString
			let fullRange = NSRange(location: 0, length: nsLine.length)

			if let match = declRegex?.firstMatch(in: line, options: [], range: fullRange),
			   match.numberOfRanges >= 3 {
				let kindStr = nsLine.substring(with: match.range(at: 1))
				let target = nsLine.substring(with: match.range(at: 2))
				if let kind = ObjectKind(rawValue: kindStr) {
					let currentBase = scopeStack.last?.path ?? []
					let resolved = resolveACPIPath(target, base: currentBase)
					if let lastSeg = resolved.last, let name4 = normalizeNameSeg(lastSeg), kind.isRenameable {
						rawEntries.append((
							path: "\\" + resolved.joined(separator: "."),
							kind: kind,
							rawName: lastSeg,
							name4: name4,
							lineIndex: idx
						))
					}
					if kind != .name {
						pendingScopePath = resolved
					}
				}
			}

			for ch in line {
				if ch == "{" {
					braceDepth += 1
					if let scopePath = pendingScopePath {
						scopeStack.append((braceDepth: braceDepth, path: scopePath))
						pendingScopePath = nil
					}
				} else if ch == "}" {
					while let last = scopeStack.last, last.braceDepth >= braceDepth {
						scopeStack.removeLast()
					}
					braceDepth = max(0, braceDepth - 1)
				}
			}
		}

		let amlBytes = amlData.map { [UInt8]($0) }
		return rawEntries.enumerated().map { idx, item in
			let offset = amlBytes.flatMap { findAMLOffset(afterLine: item.lineIndex, in: lines, name4: item.name4, amlBytes: $0) }
			return Entry(
				id: idx,
				path: item.path,
				kind: item.kind,
				rawName: item.rawName,
				name4: item.name4,
				lineNumber: item.lineIndex + 1,
				amlOffset: offset
			)
		}
	}

	private static func findAMLOffset(afterLine lineIndex: Int, in lines: [String], name4: String, amlBytes: [UInt8]) -> Int? {
		let nameBytes = Array(name4.utf8)
		var startAddress: Int?
		var blockBytes: [UInt8] = []
		var startedHex = false

		for i in (lineIndex + 1)..<lines.count {
			if let parsed = parseHexLine(lines[i]) {
				if !startedHex {
					startAddress = parsed.address
					startedHex = true
				}
				blockBytes.append(contentsOf: parsed.bytes)
				if blockBytes.count >= 64 { break }
			} else if startedHex {
				break
			}
		}

		guard let baseAddr = startAddress, !blockBytes.isEmpty else { return nil }
		if let relIdx = allOccurrences(of: nameBytes, in: blockBytes).first {
			let absOffset = baseAddr + relIdx
			if absOffset + 4 <= amlBytes.count, Array(amlBytes[absOffset..<(absOffset + 4)]) == nameBytes {
				return absOffset
			}
		}
		return nil
	}

	private static func resolveACPIPath(_ rawTarget: String, base: [String]) -> [String] {
		var target = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
		var stack = base

		if target.hasPrefix("\\") {
			stack = []
			target.removeFirst()
		} else {
			while target.hasPrefix("^") {
				if !stack.isEmpty { stack.removeLast() }
				target.removeFirst()
			}
		}
		let parts = target.split(separator: ".").map { String($0) }.filter { !$0.isEmpty }
		stack.append(contentsOf: parts)
		return stack
	}

	static func generatePatch(for entry: Entry, newName: String, in document: Document) -> Result<PatchResult, Error> {
		let trimmedNew = newName.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
		guard trimmedNew.count == entry.rawName.count || trimmedNew.count == 4 else {
			return .failure(NSError(domain: "ACPIRename", code: 6, userInfo: [NSLocalizedDescriptionKey: L("Find (%@) and Replace (%@) must have the exact same character length (e.g. XHC1 → XHCI, AC__ → ACX_).", entry.name4, trimmedNew)]))
		}
		guard let newName4 = normalizeNameSeg(trimmedNew) else {
			return .failure(NSError(domain: "ACPIRename", code: 4, userInfo: [NSLocalizedDescriptionKey: L("New name must be 1 to 4 valid ACPI characters (A-Z, 0-9, _).")]))
		}
		guard newName4 != entry.name4 else {
			return .failure(NSError(domain: "ACPIRename", code: 5, userInfo: [NSLocalizedDescriptionKey: L("New name must be different from the current name.")]))
		}

		let oldBytes = Array(entry.name4.utf8)
		let newBytes = Array(newName4.utf8)

		guard let aml = document.amlData else {
			return .success(PatchResult(
				entry: entry,
				newName4: newName4,
				find: Data(oldBytes),
				replace: Data(newBytes),
				count: 0,
				skip: 0,
				isUnique: false,
				note: L("Loaded from .dsl without binary .aml: generated standard 4-byte ASCII rename.")
			))
		}

		let amlBytes = [UInt8](aml)
		if let targetOffset = entry.amlOffset,
		   let pad = shortestUniquePad(at: targetOffset, oldBytes: oldBytes, in: amlBytes) {
			let start = targetOffset - pad.left
			let end = targetOffset + 4 + pad.right
			let findSlice = Array(amlBytes[start..<end])
			var replaceSlice = findSlice
			for i in 0..<4 {
				replaceSlice[pad.left + i] = newBytes[i]
			}
			return .success(PatchResult(
				entry: entry,
				newName4: newName4,
				find: Data(findSlice),
				replace: Data(replaceSlice),
				count: 1,
				skip: 0,
				isUnique: true,
				note: L("Unique %d-byte AML match found (Count: 1, Skip: 0).", findSlice.count)
			))
		}

		let total = allOccurrences(of: oldBytes, in: amlBytes).count
		return .success(PatchResult(
			entry: entry,
			newName4: newName4,
			find: Data(oldBytes),
			replace: Data(newBytes),
			count: total == 1 ? 1 : 0,
			skip: 0,
			isUnique: total == 1,
			note: total == 1
				? L("Unique 4-byte AML match found (Count: 1, Skip: 0).")
				: L("Could not isolate a unique byte window (%d occurrences in DSDT).", total)
		))
	}

	private static func shortestUniquePad(at offset: Int, oldBytes: [UInt8], in amlBytes: [UInt8]) -> (left: Int, right: Int)? {
		let maxLeft = min(32, offset)
		let maxRight = min(32, amlBytes.count - (offset + 4))
		guard maxLeft >= 0, maxRight >= 0 else { return nil }

		func isUnique(left: Int, right: Int) -> Bool {
			let slice = Array(amlBytes[(offset - left)..<(offset + 4 + right)])
			let hits = allOccurrences(of: slice, in: amlBytes)
			return hits.count == 1 && hits[0] == (offset - left)
		}

		if isUnique(left: 0, right: 0) {
			return (0, 0)
		}

		var candidates: [(left: Int, right: Int)] = []

		for r in stride(from: 1, through: maxRight, by: 1) {
			if isUnique(left: 0, right: r) {
				candidates.append((0, r))
				break
			}
		}

		for l in stride(from: 1, through: maxLeft, by: 1) {
			if isUnique(left: l, right: 0) {
				candidates.append((l, 0))
				break
			}
		}

		var l = 0
		var r = 0
		while l < maxLeft || r < maxRight {
			if r <= l && r < maxRight {
				r += 1
			} else if l < maxLeft {
				l += 1
			} else if r < maxRight {
				r += 1
			}
			if isUnique(left: l, right: r) {
				candidates.append((l, r))
				break
			}
		}

		return candidates.min(by: { ($0.left + $0.right) < ($1.left + $1.right) })
	}

	private static func allOccurrences(of needle: [UInt8], in haystack: [UInt8]) -> [Int] {
		guard !needle.isEmpty, haystack.count >= needle.count else { return [] }
		var result: [Int] = []
		let limit = haystack.count - needle.count
		var i = 0
		while i <= limit {
			var match = true
			for j in 0..<needle.count {
				if haystack[i + j] != needle[j] {
					match = false
					break
				}
			}
			if match {
				result.append(i)
			}
			i += 1
		}
		return result
	}
}
