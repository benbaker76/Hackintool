//
//  ACPIRenameViewController.swift
//  Hackintool
//
//  UI for browsing DSDT ACPI paths and generating unique OpenCore/Clover
//  ACPI binary rename patches.
//

import Cocoa

final class ACPIRenameViewController: NSViewController, SectionContent, NSTextFieldDelegate {
	private var document: ACPIRename.Document?
	private var currentPatch: ACPIRename.PatchResult?
	private var kindFilter: ACPIRename.ObjectKind = .device

	private lazy var table = DataTableViewController<ACPIRename.Entry>(columns: [
		DataColumn("Path", "ACPI Path", width: 460, monospaced: true) { $0.path },
		DataColumn("Kind", "Type", width: 110) { L($0.kind.rawValue) },
		DataColumn("Line", "Line", width: 80, monospaced: true, alignment: .right, sortKey: { .number(Double($0.lineNumber)) }) { String($0.lineNumber) },
	])

	private lazy var kindControl: NSSegmentedControl = {
		let control = NSSegmentedControl(labels: ["Device", "Method", "Name"], trackingMode: .selectOne, target: self, action: #selector(kindFilterChanged(_:)))
		control.selectedSegment = 0
		control.controlSize = .small
		return control
	}()

	private lazy var findDisplayField: NSTextField = {
		let field = NSTextField(labelWithString: "—")
		field.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
		field.lineBreakMode = .byTruncatingMiddle
		field.isSelectable = true
		return field
	}()

	private lazy var replaceField: NSTextField = {
		let field = NSTextField(string: "")
		field.placeholderString = "EC__"
		field.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
		field.controlSize = .regular
		field.delegate = self
		field.target = self
		field.action = #selector(generatePatch(_:))
		return field
	}()

	private lazy var findHexField: NSTextField = {
		let field = NSTextField(labelWithString: "—")
		field.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
		field.lineBreakMode = .byTruncatingMiddle
		field.isSelectable = true
		return field
	}()

	private lazy var replaceHexField: NSTextField = {
		let field = NSTextField(labelWithString: "—")
		field.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
		field.lineBreakMode = .byTruncatingMiddle
		field.isSelectable = true
		return field
	}()

	private lazy var copyFindButton = ControlBar.iconButton(.copy, toolTip: "Copy Find", target: self, action: #selector(copyFindHex(_:)))
	private lazy var copyReplaceButton = ControlBar.iconButton(.copy, toolTip: "Copy Replace", target: self, action: #selector(copyReplaceHex(_:)))

	private lazy var bootloaderPopUp = ControlBar.popUp([L("Auto Detect"), "Clover", "OpenCore"], target: self, action: #selector(bootloaderChanged(_:)))
	private lazy var sourceLabel = ControlBar.label("No DSDT loaded")
	private lazy var statusLabel: NSTextField = {
		let label = ControlBar.label("Select an ACPI path from the list above.")
		label.lineBreakMode = .byWordWrapping
		label.maximumNumberOfLines = 2
		return label
	}()

	private lazy var copyButton = ControlBar.button("Copy", symbol: .copy, target: self, action: #selector(copyOutput(_:)))
	private lazy var applyButton = ControlBar.button("Save to config.plist…", symbol: .export, target: self, action: #selector(saveToConfig(_:)))

	private lazy var outputTextView: NSTextView = {
		let textView = NSTextView()
		textView.isEditable = false
		textView.isRichText = false
		textView.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
		textView.textContainerInset = NSSize(width: 8, height: 8)
		textView.autoresizingMask = [.width]
		return textView
	}()

	override func loadView() {
		addChild(table)
		bootloaderPopUp.selectItem(at: Settings.selectedBootloader.rawValue)
		setPatchActionsEnabled(false)

		table.onSelectionChange = { [weak self] rows in
			guard let self = self else { return }
			guard let entry = rows.first else {
				self.findDisplayField.stringValue = "—"
				self.clearPatchOutput(status: L("Select an ACPI path from the list above."))
				return
			}
			self.findDisplayField.stringValue = entry.rawName == entry.name4 ? "\(entry.path)  (\(entry.name4))" : "\(entry.path)  (\(entry.rawName) → \(entry.name4))"
			let suggested = self.suggestedRename(for: entry.name4)
			self.replaceField.placeholderString = entry.name4
			self.replaceField.stringValue = suggested == entry.name4 ? "" : suggested
			self.generatePatch(nil)
		}

		let header = ControlBar.make([
			ControlBar.button("Read System DSDT", symbol: .eye, target: self, action: #selector(readSystemDSDT(_:))),
			ControlBar.button("Open DSDT…", symbol: .folder, target: self, action: #selector(openDSDT(_:))),
			kindControl,
		], trailing: [
			sourceLabel,
		])

		func hexRow(field: NSTextField, button: NSButton) -> NSView {
			let row = NSStackView(views: [field, button])
			row.orientation = .horizontal
			row.alignment = .centerY
			row.spacing = 6
			field.setContentHuggingPriority(.defaultLow, for: .horizontal)
			button.setContentHuggingPriority(.required, for: .horizontal)
			return row
		}

		let formGrid = Form.grid([
			("Find", findDisplayField),
			("Replace", replaceField),
			("Find (Hex)", hexRow(field: findHexField, button: copyFindButton)),
			("Replace (Hex)", hexRow(field: replaceHexField, button: copyReplaceButton)),
			("Bootloader", bootloaderPopUp),
		])

		let leftStack = NSStackView(views: [formGrid, statusLabel])
		leftStack.orientation = .vertical
		leftStack.alignment = .leading
		leftStack.spacing = 8
		leftStack.edgeInsets = NSEdgeInsets(top: 22, left: 16, bottom: 10, right: 16)
		formGrid.widthAnchor.constraint(equalTo: leftStack.widthAnchor, constant: -32).isActive = true
		statusLabel.widthAnchor.constraint(equalTo: leftStack.widthAnchor, constant: -32).isActive = true

		let scrollView = NSScrollView()
		scrollView.hasVerticalScroller = true
		scrollView.hasHorizontalScroller = true
		scrollView.borderType = .bezelBorder
		scrollView.documentView = outputTextView

		let actionRow = NSStackView(views: [copyButton, applyButton])
		actionRow.orientation = .horizontal
		actionRow.alignment = .centerY
		actionRow.spacing = 8

		let rightStack = NSStackView(views: [scrollView, actionRow])
		rightStack.orientation = .vertical
		rightStack.alignment = .trailing
		rightStack.spacing = 8
		rightStack.edgeInsets = NSEdgeInsets(top: 22, left: 12, bottom: 10, right: 16)
		scrollView.widthAnchor.constraint(equalTo: rightStack.widthAnchor, constant: -28).isActive = true

		let bottomSplit = NSSplitView()
		bottomSplit.isVertical = true
		bottomSplit.dividerStyle = .thin
		bottomSplit.addArrangedSubview(leftStack)
		bottomSplit.addArrangedSubview(rightStack)
		let leftWidth = leftStack.widthAnchor.constraint(equalTo: bottomSplit.widthAnchor, multiplier: 0.48)
		leftWidth.priority = .defaultLow
		leftWidth.isActive = true

		let split = NSSplitView()
		split.isVertical = false
		split.dividerStyle = .thin
		split.addArrangedSubview(table.view)
		split.addArrangedSubview(ControlBar.pane("ACPI Patch", symbol: .wand, content: bottomSplit))
		let topHeight = split.arrangedSubviews[0].heightAnchor.constraint(equalTo: split.heightAnchor, multiplier: 0.48)
		topHeight.priority = .defaultLow
		topHeight.isActive = true

		view = ControlBar.stack(header: header, content: split)
	}

	override func viewDidLoad() {
		super.viewDidLoad()
		readSystemDSDT(nil)
	}

	private func setPatchActionsEnabled(_ enabled: Bool) {
		copyFindButton.isEnabled = enabled
		copyReplaceButton.isEnabled = enabled
		copyButton.isEnabled = enabled
		applyButton.isEnabled = enabled
	}

	private func clearPatchOutput(status: String) {
		currentPatch = nil
		findHexField.stringValue = "—"
		replaceHexField.stringValue = "—"
		outputTextView.string = ""
		setPatchActionsEnabled(false)
		statusLabel.stringValue = status
	}

	// MARK: SectionContent

	var canRefresh: Bool { return true }
	func refresh() { readSystemDSDT(nil) }
	var searchPlaceholder: String? { return table.searchPlaceholder }
	func search(_ text: String) { table.search(text) }

	// MARK: NSTextFieldDelegate

	func controlTextDidChange(_ obj: Notification) {
		generatePatch(nil)
	}

	// MARK: Actions

	@objc private func readSystemDSDT(_ sender: Any?) {
		// Only complain when asked: the page reads the system DSDT on its own when it opens.
		load(ACPIRename.loadSystemDSDT, errorTitle: sender != nil ? "Couldn't read system DSDT." : nil)
	}

	@objc private func openDSDT(_ sender: Any?) {
		FilePanels.open(allowedExtensions: ["aml", "dsl"]) { [weak self] url in
			self?.load({ ACPIRename.loadFile(at: url) }, errorTitle: "Couldn't read the DSDT file.")
		}
	}

	/// Disassembling a DSDT with iasl takes a moment, so do it off the main thread.
	private func load(_ work: @escaping () -> Result<ACPIRename.Document, Error>, errorTitle: String?) {
		sourceLabel.stringValue = L("Loading…")
		DispatchQueue.global(qos: .userInitiated).async { [weak self] in
			let result = work()
			DispatchQueue.main.async {
				guard let self = self else { return }
				switch result {
				case .success(let doc):
					self.applyDocument(doc)
				case .failure(let error):
					self.updateFilteredRows()
					if self.document == nil { self.sourceLabel.stringValue = L("No DSDT loaded") }
					if let errorTitle = errorTitle {
						Alerts.error(errorTitle, error.localizedDescription)
					}
				}
			}
		}
	}

	private func applyDocument(_ doc: ACPIRename.Document) {
		document = doc
		findDisplayField.stringValue = "—"
		replaceField.stringValue = ""
		updateFilteredRows()
		clearPatchOutput(status: L("Select an ACPI path from the list above."))
	}

	private func updateFilteredRows() {
		guard let doc = document else {
			table.setRows([])
			return
		}
		let filtered = doc.entries.filter { $0.kind == kindFilter }
		sourceLabel.stringValue = "\(doc.sourceName) (\(filtered.count))"
		table.setRows(filtered)
	}

	@objc private func kindFilterChanged(_ sender: NSSegmentedControl) {
		switch sender.selectedSegment {
		case 1: kindFilter = .method
		case 2: kindFilter = .name
		default: kindFilter = .device
		}
		updateFilteredRows()
	}

	@objc private func bootloaderChanged(_ sender: NSPopUpButton) {
		Settings.selectedBootloader = BootloaderChoice(rawValue: sender.indexOfSelectedItem) ?? .autoDetect
		generatePatch(nil)
	}

	@objc private func generatePatch(_ sender: Any?) {
		guard let doc = document, let entry = table.selectedRows.first else {
			if sender != nil {
				Alerts.show("No ACPI path selected.", "Select a Device or Method from the list first.")
			}
			return
		}
		let targetName = replaceField.stringValue
		if targetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
			clearPatchOutput(status: L("Enter a 4-character target name in Replace."))
			return
		}

		switch ACPIRename.generatePatch(for: entry, newName: targetName, in: doc) {
		case .success(let patch):
			currentPatch = patch
			findHexField.stringValue = patch.findHex
			replaceHexField.stringValue = patch.replaceHex
			statusLabel.stringValue = patch.note
			outputTextView.string = formatPatchXML(patch, format: BootloaderConfigFormat.current)
			setPatchActionsEnabled(true)
		case .failure(let error):
			clearPatchOutput(status: error.localizedDescription)
			if sender != nil {
				Alerts.error("Invalid ACPI Rename", error.localizedDescription)
			}
		}
	}

	@objc private func copyFindHex(_ sender: Any?) {
		guard let patch = currentPatch else { return }
		Pasteboard.copy(patch.findHex)
	}

	@objc private func copyReplaceHex(_ sender: Any?) {
		guard let patch = currentPatch else { return }
		Pasteboard.copy(patch.replaceHex)
	}

	@objc private func copyOutput(_ sender: Any?) {
		Pasteboard.copy(outputTextView.string)
	}

	@objc private func saveToConfig(_ sender: Any?) {
		guard let patch = currentPatch else { return }
		let performSave = {
			let comment = "Rename \(patch.entry.path) (\(patch.entry.name4) to \(patch.newName4))"
			ConfigPlistPicker.choose { config, url in
				config.addACPIPatch(find: patch.find, replace: patch.replace, comment: comment, count: patch.count, skip: patch.skip)
				do {
					try config.write(to: url)
				} catch {
					Alerts.error("Couldn't write the config.plist.", error.localizedDescription)
				}
			}
		}
		if !patch.isUnique {
			Alerts.confirm(L("Non-unique ACPI Rename"), L("This patch does not match a single unique byte sequence in the DSDT and may affect multiple entries. Save anyway?"), confirmTitle: L("Save")) { confirmed in
				if confirmed { performSave() }
			}
		} else {
			performSave()
		}
	}

	private func suggestedRename(for name4: String) -> String {
		switch name4 {
		case "EC0_": return "EC__"
		case "H_EC": return "EC__"
		case "ECDV": return "EC__"
		case "_PTS": return "ZPTS"
		case "_WAK": return "ZWAK"
		case "_DSM": return "XDSM"
		case "_OSI": return "XOSI"
		case "GFX0": return "IGPU"
		case "PEGP": return "GFX0"
		case "HECI": return "IMEI"
		case "HDAS": return "HDEF"
		case "AZAL": return "HDEF"
		case "SAT0": return "SATA"
		case "EHC1": return "EH01"
		case "EHC2": return "EH02"
		case "XHC1": return "XHCI"
		default:
			if name4.hasPrefix("_") {
				return "X" + name4.dropFirst()
			}
			return name4
		}
	}

	private func formatPatchXML(_ patch: ACPIRename.PatchResult, format: BootloaderConfigFormat) -> String {
		let config = ConfigPlist(format: format)
		let comment = "Rename \(patch.entry.path) (\(patch.entry.name4) to \(patch.newName4))"
		config.addACPIPatch(find: patch.find, replace: patch.replace, comment: comment, count: patch.count, skip: patch.skip)
		return config.xmlString
	}
}
