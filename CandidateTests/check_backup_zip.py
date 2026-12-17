"""ZIP32 boundary and compatibility checks with synthetic data and the real Swift codec."""
from pathlib import Path
import subprocess
import tempfile
import zipfile

source = (Path(__file__).resolve().parents[1] / 'Mocca/BackupService.swift').read_text()
swift = '''
import Foundation
import zlib
enum ErrorLocalization {
    static func lookup(_ text:String) -> String { text }
    static func format(_ text:String, _ arguments:[String]) -> String { text }
}
'''
swift += source[source.index("enum BackupServiceError:"):source.index("/// One user-requested restore")]
swift += source[source.index("private struct ZipArchiveWriter {"):]
swift += r'''
func run() throws {
    let root = URL(fileURLWithPath:CommandLine.arguments[1])
    let file = root.appendingPathComponent("backup.zip")
    var archive = ZipArchiveWriter()
    for i in 0..<65_535 { try archive.addFile(path:"attachments/\(i)",data:Data([0x41])) }
    do {
        try archive.addFile(path:"manifest.json",data:Data())
        fatalError("65,536 accepted")
    } catch BackupServiceError.tooManyEntries {}
    try archive.write(to:file)
    let data = try Data(contentsOf:file, options:.mappedIfSafe)
    let entries = try ZipArchiveReader(data:data).entries
    precondition(entries.count == 65_535 && entries["attachments/65534"] == Data([0x41]))
    print("65,535 round-trip OK; 65,536 rejected before publication")
    var sizes = ZipArchiveWriter()
    let max32 = Int(UInt32.max)
    for n in [-1,max32,max32+1,Int.max] {
        do {
            try sizes.addFile(path:"huge",size:n) { fatalError("oversized data accessed") }
            fatalError("unrepresentable file length")
        } catch BackupServiceError.fileTooLarge {}
    }
    let overhead = 22 + 30 + 46 + 2
    do {
        try sizes.addFile(path:"a",size:max32-overhead+1) { fatalError("overhead ignored") }
        fatalError("archive just over limit accepted")
    } catch BackupServiceError.archiveTooLarge {}
    try sizes.addFile(path:"a",size:max32-overhead) { fatalError("payload loaded before preflight") }
    do {
        try sizes.addFile(path:"b",data:Data())
        fatalError("total size not checked")
    } catch BackupServiceError.archiveTooLarge {}
    print("ZIP32 file, total, local header, directory and trailer bounds OK without allocating GiB")
    var small = ZipArchiveWriter()
    let name = "attachments/附件🎈.txt"
    let body = Data("Mocca & 简单".utf8)
    try small.addFile(path:name,data:body)
    try small.addFile(path:"empty",data:Data())
    for path in ["", name, "a/../b", "a//b", "a\\b", String(repeating:"界",count:21_846)] {
        do { try small.addFile(path:path,data:Data()); fatalError("bad name accepted") }
        catch BackupServiceError.invalidBackup {}
    }
    let other = root.appendingPathComponent("small.zip")
    try small.write(to:other)
    let bytes = try Data(contentsOf:other)
    let inspected = try ZipArchiveReader(data:bytes, inspectingSafetyCopy:true).entries
    precondition(inspected[name] == body && inspected["empty"] == Data())
    var broken=bytes
    broken[30+name.utf8.count] ^= 1
    do { _ = try ZipArchiveReader(data:broken, inspectingSafetyCopy:true); fatalError("corruption missed") }
    catch BackupServiceError.checksumMismatch {}
    do { _ = try ZipArchiveReader(data:Data(bytes.dropLast())); fatalError("truncation missed") }
    catch BackupServiceError.invalidBackup {}
    var failed = ZipArchiveWriter()
    try failed.addFile(path:"different",size:10) {Data([1])}
    let before = try FileManager.default.contentsOfDirectory(atPath:root.path).sorted()
    do { try failed.write(to:other); fatalError("file size drift allowed") }
    catch BackupServiceError.checksumMismatch {}
    let after = try FileManager.default.contentsOfDirectory(atPath:root.path).sorted()
    let unchanged = try Data(contentsOf:other)
    precondition(before == after && unchanged == bytes)
    let old = try Data(contentsOf:root.appendingPathComponent("legacy.zip"))
    let legacy = try ZipArchiveReader(data:old)
    precondition(legacy.entries["attachments/old.txt"] == Data("legacy".utf8))
    print("Unicode, duplicate names, corruption, truncation, failed write cleanup and old Deflate OK")
}
try run()
'''
with tempfile.TemporaryDirectory(prefix='mocca-zip-check-') as tmp:
    root = Path(tmp)
    with zipfile.ZipFile(root / 'legacy.zip','w',zipfile.ZIP_DEFLATED) as z:
        z.writestr('attachments//privateold.txt', b'legacy')
    (root / 'main.swift').write_text(swift)
    subprocess.run(['xcrun','swiftc','-swift-version','6','-O',str(root/'main.swift'),'-o',str(root/'check')],check=True)
    subprocess.run([str(root/'check'),tmp],check=True)
    with zipfile.ZipFile(root / 'backup.zip') as z:
        assert len(z.infolist()) == 65535 and z.testzip() is None
    with zipfile.ZipFile(root / 'small.zip') as z:
        assert z.read('attachments/附件🎈.txt').decode() == 'Mocca & 简单' and z.read('empty') == b''
    print("PASS independent Python reader verified both Swift exports and all CRCs")
