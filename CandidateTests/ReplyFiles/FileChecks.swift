import Foundation
import ZIPFoundation

@main enum Test {
  static func main() async throws {
    func make(_ paths: [String], zip: String? = nil, text: String = "hello") throws
      -> ReplyFileRequest
    {
      var a: [String: Any] = ["files": paths.map { ["filename": $0, "content": text] }]
      a["zip_name"] = zip
      return try ReplyFileRequest(arguments: a)
    }
    func rejects(_ names: [String], _ zip: String? = nil, text: String = "text") {
      do {
        _ = try make(names, zip: zip, text: text)
        fatalError("invalid accepted")
      } catch { print("PASS reject", names.first ?? "(empty)", error) }
    }
    precondition(JSONSerialization.isValidJSONObject(ReplyFileRequest.definition))
    let function = ReplyFileRequest.definition["function"] as! [String: Any]
    let description = function["description"] as! String
    precondition(function["name"] as? String == "send_files")
    for term in ["UTF-8", "Swift", "HTML", "CSV", "SVG", "ZIP", "zip_name"] {
      precondition(description.contains(term))
    }
    let examples = ["View.swift", "app.py", "index.html", "app.js", "app.css", "说明.md",
                    "数据.csv", "settings.json", "image.svg", "字幕.srt"]
    _ = try make(examples, zip: "demo.zip")
    print("PASS text examples and ZIP are accepted by the file writer")
    for names in [
      [], ["../a.swift"], ["/tmp/file.txt"], ["file.pdf"], ["file.txt", "File.txt"],
      ["cat.txt ", "d.txt"], [".env"], ["folder/code.swift"], ["甲\u{202e}.swift"],
      ["é.txt", "e\u{301}.txt"], ["s.zip"],
    ] { rejects(names) }
    rejects(["a.swift"], "../Work.zip")
    rejects(["a.swift"], "Work.jar")
    rejects(["a.swift", "a.swift/b.js"], "Work.zip")
    rejects(["d/a.swift", "D/a.swift"], "Work.zip")
    rejects(["i.txt"], text: "hi\u{0}there")
    rejects((0...32).map { "a\($0).swift" })
    rejects(["1.txt"], text: String(repeating: "A", count: 4_194_305))
    let long = String(repeating: "🐱🐧 · 世界\r\n", count: 20000)
    let paths = ["a.swift", "abc.html", "图.svg", "data.json", "README", "字幕.srt", "a.md", "C.cpp"]
    let split = try await make(paths, text: long).prepare()
    precondition(split.map(\.name) == paths)
    for file in split {
      let bytes = try Data(contentsOf: file.url)
      precondition(bytes == Data(long.utf8))
    }
    print("PASS exact bytes, 8 separate files")
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    for name in ["旅行.md", "A.MARKDOWN", "Note.Txt", "readme", "README", "readme.mD"] {
      let file = dir.appendingPathComponent(name)
      for content in ["", "# 一\r\n\r\n\t二  \n**三**\n", long] {
        try Data(content.utf8).write(to: file)
        let decoded = try ReplyFileReading.read(file, name: name)
        precondition(decoded.map { Data($0.utf8) } == Data(content.utf8))
      }
    }
    for name in ["a.swift", "index.html", "a.csv", "README.json", "README.zip", "LICENSE", "a.md.exe"] {
      precondition(!ReplyFileReading.supports(name))
    }
    let bad = dir.appendingPathComponent("bad.txt")
    for data in [Data([0xff]), Data([97, 0, 98]), Data(repeating: 65, count: ReplyFileRequest.maxBytes + 1)] {
      try data.write(to: bad)
      let decoded = try ReplyFileReading.read(bad, name: bad.lastPathComponent)
      precondition(decoded == nil)
    }
    try Data("# kept".utf8).write(to: bad)
    let restored = try ReplyFileReading.read(bad, name: "README")
    let skip = try ReplyFileReading.read(bad, name: "script.py")
    precondition(restored == "# kept" && skip == nil)
    print("PASS preview routing, original bytes, invalid UTF-8, binary and oversize fallback")
    for text in [long, ""] {
      let files = try await make(["工作室/示例.swift", "布丁.txt"], zip: "测试.zip", text: text).prepare()
      let url = files[0].url
      let zip = try Archive(url: url, accessMode: .read)
      precondition(Array(zip).count == 2)
      for item in zip {
        var bytes = Data()
        let check = try zip.extract(item) { bytes.append($0) }
        precondition(check == item.checksum && bytes == Data(text.utf8))
      }
      print("PASS ZIP", text.utf8.count)
      withExtendedLifetime(files) {}
    }
    let req = try make(["main.swift"], zip: "swift.zip", text: long)
    let task = Task { try await req.prepare() }
    task.cancel()
    do {
      _ = try await task.value
      fatalError("unexpected success")
    } catch is CancellationError { print("PASS cancellation") }
  }
}
