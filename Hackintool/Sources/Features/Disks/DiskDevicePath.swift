//
//  DiskDevicePath.swift
//  Hackintool
//
//  The UEFI device path of a disk or GPT partition, as OpenCore's Misc ▸ Entries wants it:
//  PciRoot(0x0)/Pci(0x1D,0x0)/Pci(0x0,0x0)/NVMe(0x1,40-63-90-21-57-38-25-00)/HD(1,GPT,<GUID>,0x28,0x64000)
//
//  Built from the I/O Registry: the PCI path of the storage controller, an NVMe or Sata node
//  for the drive, and an HD node from the partition's IOMedia. The NVMe EUI-64 comes from the
//  drive's Identify Namespace data, read through IONVMeFamily's SMART plug-in (as smartmontools
//  does). When the firmware's boot-device-path is on the same drive, its NVMe or Sata node is
//  used instead, since that is exactly what the firmware built.
//

import Foundation
import IOKit

enum DiskDevicePath {
	enum Failure: Error {
		case notFound
		case mbr
		case unsupportedBus(String)
		case noPCIDevice
		case noEUI64

		var message: String {
			switch self {
			case .notFound: return L("The disk wasn't found in the I/O Registry.")
			case .mbr: return L("Only GPT partitions are supported.")
			case .unsupportedBus(let bus): return L("Drives on %@ aren't supported yet; only NVMe and SATA are.", bus)
			case .noPCIDevice: return L("The drive's PCI controller wasn't found.")
			case .noEUI64: return L("Couldn't read the drive's NVMe namespace data.")
			}
		}
	}

	/// The device path for a BSD name ("disk0", "disk0s1"). APFS volumes resolve to the
	/// partition holding their container.
	/// `requirePCI` is false only for the self-test on Apple silicon, whose SSD isn't on PCI.
	static func path(forBSDName bsdName: String, requirePCI: Bool = true) -> Result<String, Failure> {
		guard let matching = IOBSDNameMatching(kIOMainPortDefaultCompat, 0, bsdName),
		      let media = IORegistryEntry(owning: IOServiceGetMatchingService(kIOMainPortDefaultCompat, matching)) else {
			return .failure(.notFound)
		}
		let chain = [media] + media.ancestors()

		// The partition: the nearest IOMedia that a partition scheme published.
		var partition: IORegistryEntry?
		for entry in chain where entry.conforms(to: "IOMedia") {
			// APFS volumes and containers sit on AppleAPFSContainer / AppleAPFSContainerScheme,
			// which are partition schemes too; the GPT partition is further down.
			guard let scheme = entry.parent(), scheme.conforms(to: "IOPartitionScheme"),
			      !scheme.className.hasPrefix("AppleAPFS") else { continue }
			guard scheme.conforms(to: "IOGUIDPartitionScheme") else { return .failure(.mbr) }
			partition = entry
			break
		}
		// The physical disk: the whole IOMedia below the partition (or the disk itself).
		let diskChain = partition.map { [$0] + $0.ancestors() } ?? chain
		guard let disk = diskChain.first(where: { $0.conforms(to: "IOMedia") && ($0.property("Whole") as? Bool) == true && !isAPFS($0) }) else {
			return .failure(.notFound)
		}
		let diskAncestors = disk.ancestors()

		var nodes: [String] = []
		if let pciEntry = diskAncestors.first(where: { $0.conforms(to: "IOPCIDevice") }), let pci = PCIDevice(entry: pciEntry) {
			nodes.append(pci.devicePath)
		} else if requirePCI {
			return .failure(.noPCIDevice)
		} else {
			nodes.append("<no PCI>")
		}

		switch storageNode(for: disk, ancestors: diskAncestors) {
		case .success(let node): nodes.append(firmwareStorageNode(for: disk) ?? node)
		case .failure(let failure): return .failure(failure)
		}

		if let partition = partition, let node = hardDriveNode(partition: partition, disk: disk) {
			nodes.append(node)
		}
		return .success(nodes.joined(separator: "/"))
	}

	// MARK: Nodes

	/// HD(<partition>,GPT,<GUID>,<start LBA>,<size in LBAs>).
	private static func hardDriveNode(partition: IORegistryEntry, disk: IORegistryEntry) -> String? {
		guard let number = IOValue.uint32(partition.property("Partition ID")),
		      let guid = partition.string("UUID"),
		      let base = IOValue.uint64(partition.property("Base")),
		      let size = IOValue.uint64(partition.property("Size")) else { return nil }
		let blockSize = max(IOValue.uint64(disk.property("Preferred Block Size")) ?? 512, 1)
		return String(format: "HD(%u,GPT,%@,0x%llX,0x%llX)", number, guid.uppercased(), base / blockSize, size / blockSize)
	}

	/// NVMe(<namespace>,<EUI-64>) or Sata(<port>,0xFFFF,0x0).
	private static func storageNode(for disk: IORegistryEntry, ancestors: [IORegistryEntry]) -> Result<String, Failure> {
		if let namespace = ancestors.first(where: { $0.property("NamespaceID") != nil }) {
			let nsid = IOValue.uint32(namespace.property("NamespaceID")) ?? 1
			let diskSize = IOValue.uint64(disk.property("Size")) ?? 0
			let blockSize = IOValue.uint64(disk.property("Preferred Block Size")) ?? 512
			let smart = ancestors.first { $0.property("NVMe SMART Capable") != nil } ?? namespace
			guard let eui = NVMeIdentify.eui64(service: smart, namespace: nsid, expectedBlocks: diskSize / max(blockSize, 1)) else {
				return .failure(.noEUI64)
			}
			return .success(nvmeNode(namespace: nsid, eui: eui))
		}
		if let port = ancestors.first(where: { $0.conforms(to: "AppleAHCIPort") }) {
			let number = UInt32(port.location() ?? "", radix: 16) ?? 0
			return .success(String(format: "Sata(0x%X,0xFFFF,0x0)", number))
		}
		let bus = ancestors.lazy.compactMap { ($0.property("Protocol Characteristics") as? [String: Any])?["Physical Interconnect"] as? String }.first
		return .failure(.unsupportedBus(bus ?? L("this bus")))
	}

	/// EDK2 prints the EUI-64 bytes last to first: Samsung's 00-25-38-… OUI comes out as …-38-25-00.
	private static func nvmeNode(namespace: UInt32, eui: [UInt8]) -> String {
		let text = eui.reversed().map { String(format: "%02X", $0) }.joined(separator: "-")
		return String(format: "NVMe(0x%X,%@)", namespace, text)
	}

	private static func isAPFS(_ media: IORegistryEntry) -> Bool {
		return media.className.hasPrefix("AppleAPFS")
	}

	// MARK: Firmware cross-check

	/// The NVMe or Sata node of IODeviceTree:/chosen boot-device-path, when its HD node is a
	/// partition on `disk`.
	private static func firmwareStorageNode(for disk: IORegistryEntry) -> String? {
		guard let data = IORegistryEntry(path: "IODeviceTree:/chosen")?.data("boot-device-path") else { return nil }
		let (storage, guid) = storageAndPartition(inDevicePath: [UInt8](data))
		guard let storage = storage, let guid = guid else { return nil }
		let bootPartition = IORegistryEntry.services(matching: "IOMedia").first { $0.string("UUID")?.uppercased() == guid }
		let onDisk = bootPartition?.ancestors().contains { $0.registryID == disk.registryID } ?? false
		return onDisk ? storage : nil
	}

	/// The NVMe or Sata node text and the GPT partition GUID of a binary device path.
	static func storageAndPartition(inDevicePath bytes: [UInt8]) -> (storage: String?, guid: String?) {
		var storage: String?
		var guid: String?
		var offset = 0
		while offset + 4 <= bytes.count {
			let type = bytes[offset], subtype = bytes[offset + 1]
			let length = Int(bytes[offset + 2]) | Int(bytes[offset + 3]) << 8
			guard length >= 4, offset + length <= bytes.count, type != 0x7F else { break }
			let node = Array(bytes[offset..<offset + length])
			switch (type, subtype) {
			case (0x03, 0x17) where length >= 16:
				storage = nvmeNode(namespace: le32(node, 4), eui: Array(node[8..<16]))
			case (0x03, 0x12) where length >= 10:
				storage = String(format: "Sata(0x%X,0x%X,0x%X)", le16(node, 4), le16(node, 6), le16(node, 8))
			case (0x04, 0x01) where length >= 42 && node[41] == 0x02:
				guid = guidString(Array(node[24..<40]))
			default:
				break
			}
			offset += length
		}
		return (storage, guid)
	}

	private static func le16(_ bytes: [UInt8], _ at: Int) -> UInt32 {
		return UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8
	}

	private static func le32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
		return le16(bytes, at) | le16(bytes, at + 2) << 16
	}

	/// An EFI_GUID (mixed endian) as text.
	private static func guidString(_ b: [UInt8]) -> String {
		return String(format: "%02X%02X%02X%02X-%02X%02X-%02X%02X-%02X%02X-%02X%02X%02X%02X%02X%02X",
		              b[3], b[2], b[1], b[0], b[5], b[4], b[7], b[6], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15])
	}
}

/// Identify Namespace data through IONVMeFamily's NVMeSMARTLib plug-in.
enum NVMeIdentify {
	private static let userClientTypeID = CFUUIDCreateFromString(nil, "AA0FA6F9-C2D6-457F-B10B-59A13253292F" as CFString)
	private static let interfaceID = CFUUIDCreateFromString(nil, "CCD1DB19-FD9A-4DAF-BF95-12454B230AB6" as CFString)
	private static let plugInInterfaceID = CFUUIDCreateFromString(nil, "C244E858-109C-11D4-91D4-0050E4C6426F" as CFString)

	private typealias GetIdentifyData = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UInt32) -> IOReturn
	private typealias Release = @convention(c) (UnsafeMutableRawPointer?) -> UInt32

	/// The namespace's EUI-64 (Identify Namespace bytes 120-127, in drive order). The data is
	/// only trusted when its size field (NSZE, bytes 0-7) matches the disk's size in blocks.
	static func eui64(service: IORegistryEntry, namespace: UInt32, expectedBlocks: UInt64) -> [UInt8]? {
		guard let data = identifyNamespace(service: service, namespace: namespace), data.count >= 128 else { return nil }
		let nsze = data.prefix(8).enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
		guard expectedBlocks == 0 || nsze == expectedBlocks else { return nil }
		return Array(data[120..<128])
	}

	static func identifyNamespace(service: IORegistryEntry, namespace: UInt32) -> Data? {
		var plugIn: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
		var score: Int32 = 0
		guard IOCreatePlugInInterfaceForService(service.raw, userClientTypeID, plugInInterfaceID, &plugIn, &score) == KERN_SUCCESS,
		      let plugIn = plugIn, let plugInTable = plugIn.pointee else { return nil }
		defer { IODestroyPlugInInterface(plugIn) }

		var interface: LPVOID?
		guard plugInTable.pointee.QueryInterface(plugIn, CFUUIDGetUUIDBytes(interfaceID), &interface) == S_OK,
		      let interface = interface else { return nil }
		// IONVMeSMARTInterface: IUnknown (reserved, QueryInterface, AddRef, Release), UInt16 version,
		// UInt16 revision, then SMARTReadData and GetIdentifyData.
		let table = interface.load(as: UnsafeRawPointer.self)
		let release = table.load(fromByteOffset: 24, as: Release.self)
		defer { _ = release(interface) }
		let getIdentifyData = table.load(fromByteOffset: 48, as: GetIdentifyData.self)

		var buffer = [UInt8](repeating: 0, count: 4096)
		let result = buffer.withUnsafeMutableBytes { getIdentifyData(interface, $0.baseAddress, namespace) }
		return result == kIOReturnSuccess ? Data(buffer) : nil
	}
}
