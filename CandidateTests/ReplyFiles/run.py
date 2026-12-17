"""Exercise the actual file decoder and writer with a local ZIPFoundation checkout."""
import argparse
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
SOURCE = HERE.parents[1] / "Mocca"


def runtime():
    files = (SOURCE / "ReplyFiles.swift").read_text().split("import SwiftUI")[0]
    transfer = (SOURCE / "AIChatService.swift").read_text()
    archive = (SOURCE / "ZIPAttachments.swift").read_text()
    tools = (SOURCE / "ToolCalling.swift").read_text()
    return (
        files
        + transfer[transfer.index("final class GeneratedChatFile:"):transfer.index("private final class MistralFileTransfer")]
        + tools[tools.index("enum LocalToolName {"):tools.index("// MARK: - Tool Call Info Types")]
        + "enum ZIPAttachmentError: Error { case unsafePath }\nenum ZIPAttachmentReader {\n"
        + archive[archive.index("    nonisolated static func safePath"):archive.index("    private static func classify")]
        + "}\n"
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--zipfoundation", type=Path, required=True,
                        help="Local ZIPFoundation root from Xcode SourcePackages/checkouts")
    args = parser.parse_args()
    library = args.zipfoundation / "Sources" / "ZIPFoundation"
    if not (library / "Archive.swift").is_file():
        parser.error("Cannot find ZIPFoundation sources")
    compiler = ["xcrun", "swiftc", "-j", "1", "-swift-version", "5", "-parse-as-library"]
    with TemporaryDirectory(prefix="mocca-files-") as folder:
        dest = Path(folder)
        run([*compiler, "-module-name", "ZIPFoundation", "-emit-module", "-emit-module-path",
             dest / "ZIPFoundation.swiftmodule", "-emit-library", "-static",
             *sorted(library.glob("*.swift")), "-o", dest / "libZIPFoundation.a"], check=True)
        source = dest / "Runtime.swift"
        source.write_text(runtime())
        run([*compiler, "-I", dest, "-L", dest, "-lZIPFoundation", source,
             HERE / "FileChecks.swift", "-o", dest / "check"], check=True)
        run([dest / "check"], check=True)
