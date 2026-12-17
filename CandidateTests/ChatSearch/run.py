"""Compile the production matcher and author resolver with minimal chat test values."""
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
SOURCE = HERE.parents[1] / "Mocca"

if __name__ == "__main__":
    avatar = (SOURCE / "SearchResultAvatar.swift").read_text()
    resolver = avatar[avatar.index("enum SearchResultAuthorResolver"):avatar.index("struct AvatarImageSource")]
    with TemporaryDirectory(prefix="mocca-chatsearch-") as folder:
        dest = Path(folder)
        stub = dest / "Resolver.swift"
        stub.write_text("import Foundation\n" + resolver)
        run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library", stub,
             SOURCE / "ConversationContentSearch.swift", HERE / "ChatSearchChecks.swift",
             "-o", dest / "check"], check=True)
        run([dest / "check"], check=True)
