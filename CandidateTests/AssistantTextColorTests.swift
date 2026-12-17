
/// Append to MessageMarkdownView.swift in an isolated simulator target only.
/// Exercise the real Markdown parser, native attributed builder and attachments.
@MainActor
func inkRegressionReport() -> [String: Any] {
    let base = UIColor(red: 0.28, green: 0.19, blue: 0.18, alpha: 0.87)
    let large = UIColor.brown, small = UIColor.systemIndigo
    let on = AssistantTextColors(enabled: true, streaming: false)
    let off = AssistantTextColors(enabled: false, streaming: false)
    let live = AssistantTextColors(enabled: true, streaming: true)
    var checks = 0, fails: [String] = []
    func check(_ result: Bool, _ detail: String) {
        checks += 1
        if !result { fails.append(detail) }
    }
    func render(_ source: String, _ colors: AssistantTextColors?, stream: MarkdownDocumentParser.Stream? = nil) -> NSAttributedString {
        let blocks = stream.map { MarkdownRenderCache.streamingBlocks(for: source, stream: $0, preview: true) }
            ?? MarkdownRenderCache.blocks(for: source)
        return UnifiedSelectableProseBuilder.makeAttributedText(blocks: blocks, fontSize: 18, lineSpacing: 4,
            listItemSpacing: 4, blockSpacingScale: 1, textColor: base,
            largeHeadingColor: large, smallHeadingColor: small, fontName: nil, assistantColors: colors)
    }
    func attr(_ key: NSAttributedString.Key, _ word: String, _ s: NSAttributedString) -> Any? {
        let r = (s.string as NSString).range(of: word)
        return r.location == NSNotFound ? nil : s.attribute(key, at: r.location, effectiveRange: nil)
    }
    func color(_ word: String, _ s: NSAttributedString) -> UIColor? {
        attr(.foregroundColor, word, s) as? UIColor
    }
    let style = "{{color:pink:晚安}}"
    let raw = "开头" + style + "，再见"
    let output = render(raw, on)
    check(output.string == "开头晚安，再见", "marker removed")
    check(color("开头", output) == base && color("再见", output) == base, "body custom color and opacity")
    check(color("晚安",output) != nil && color("晚安", output) != base, "pink")
    check(color("晚安",render(raw,off)) == base && render(raw,off).string == output.string, "off")
    check(render(raw,nil).string == raw, "user and reasoning")
    check(AssistantTextColors.plain(raw) == output.string, "copy")
    for name in ["red","pink","orange","teal","green","blue","purple"] {
        let tag = "{{color:" + name + ":"
        let src = "今天" + tag + "努力了🥳}}！"
        let colored = render(src, on)
        let ui = color("努力", colored)
        check(ui != nil && ui != base, name)
        check(ui?.resolvedColor(with: UITraitCollection(userInterfaceStyle:.light)) !=
              ui?.resolvedColor(with: UITraitCollection(userInterfaceStyle:.dark)), "dynamic \(name)")
        let s = MarkdownDocumentParser.Stream()
        for n in 1...src.count {
            let prefix = String(src.prefix(n))
            let v = render(prefix, live, stream: s)
            let expected = prefix.count <= 2 ? prefix : "今天" + prefix.dropFirst(2+tag.count).filter { $0 != "}" }
            check(v.string == expected, "prefix \(prefix.debugDescription): \(v.string.debugDescription)")
            if v.string.contains("努力") { check(color("努力",v)==ui, "early tint \(prefix)") }
        }
        check(render(src,live,stream:s).isEqual(to:colored), "settle \(name)")
    }
    for target in ["[页面](https://example.org/\(style))","https://example.org/\(style)","[页面](folder/\(style))"] {
        check(AssistantTextColors.plain(target)==target, "link destination \(target)")
        check(render(target,on).string==render(target,nil).string, "link display \(target)")
    }
    let midnight = on.onBubble(0xFF21192D,opacity:1,dark:false)
    let white = on.onBubble(0xFFFFFFFF,opacity:1,dark:true)
    let middle = on.onBubble(0xFF777777,opacity:1,dark:true)
    for name in ["pink","orange","green","red","teal","blue","purple"] {
        let sample = "{{color:\(name):这里}}"
        let hue = color("这里",render(sample,on))
        check(hue?.resolvedColor(with: UITraitCollection(userInterfaceStyle:.dark)) == color("这里",render(sample,midnight)), "midnight \(name)")
        check(hue?.resolvedColor(with: UITraitCollection(userInterfaceStyle:.light)) == color("这里",render(sample,white)), "white \(name)")
        check(color("这里",render(sample,middle)) == base, "midtone \(name)")
    }
    let simple = "开头 **\(style)** / {{color:teal:**蓝绿**}} (๑´ڡ`๑) " + "`foo`" + " 与 $x^2$"
    let bold = render(simple,on)
    for w in ["晚安","蓝绿"] {
        check((attr(.font,w,bold) as? UIFont)?.fontDescriptor.symbolicTraits.contains(.traitBold) == true, "bold \(w) \(bold.string)")
        check(color(w,bold) != nil && color(w,bold) != base, "bold color \(w)")
    }
    check(bold.string.contains("(๑´ڡ`๑)"),"kaomoji")
    check(attr(.attachment,"\u{FFFC}",bold) != nil,"math")
    check(MarkdownMathRendering.copyableText(bold)?.contains("与 $x^2$") == true,"formula copy")
    check(color("foo",bold)==base, "code style")
    for face in ["(*´▽`*)","(๑´ڡ`๑)","(*´︶`*)ﾉ","( •_•)>⌐■-■","_(:3」∠)_","¯\\_(ツ)_/¯","(>_<)","(；´Д`A","👩🏽‍💻","👨‍👩‍👧‍👧","e\u{301}"] {
        let v=render("{{color:purple:\(face)}} `let x` $y$",on)
        check(v.string == face + " let x \u{fffc}", "face \(face) \(v.string)")
        check(color(face,v) != base && color("let x",v)==base, "face tint \(face)")
    }
    for sample in ["`\(style)`","``\(style) a` b``","```swift\n\(style)\n```","    \(style)","\\\(style)",
                   "$\(style)$","$$\(style)$$","\\(\(style)\\)","<kg>{\"prompt\":\"\(style)\"}</kg>",
                   "{{color:cyan:问号}}","{{ role }}","{{ message }}","{{color:red:}}","{{color:blue:甲\n乙}}"] {
        check(AssistantTextColors.plain(sample) == sample, "copy literal \(sample)")
        check(render(sample,on).string == render(sample,nil).string, "literal \(sample)")
    }
    let c = render("`\(style)` 和 \(style)",on)
    check(c.string==style+" 和 晚安" && color("{{",c)==base, "inline code literal")
    let h = render("# {{color:red:标题}}\n\n### {{color:blue:小字}}\n\n正文\(style)",on)
    let red = color("红",render("{{color:red:红}}",on))
    let blue = color("蓝",render("{{color:blue:蓝}}",on))
    check(color("标题",h)==red && color("小字",h)==blue && !h.string.contains("{{"), "heading colors")
    check(render("{{color:blue:## 大蓝色史莱姆！}}",on).string=="## 大蓝色史莱姆！", "inline hashes stay literal")
    for level in 1...6 {
        let hashes = String(repeating:"#",count:level)
        let src = hashes + " 默认{{color:red:小红}}{{color:blue:小蓝}}末尾"
        let expected = "默认小红小蓝末尾"
        let fallback = level <= 2 ? large : small
        let heading = render(src,on), disabled = render(src,off)
        let size = MarkdownReadingRhythm.headingSize(level:level, baseFontSize:18)
        check(heading.string == expected && disabled.string == expected,"heading text \(level)")
        check(color("默认",heading)==fallback && color("末尾",heading)==fallback,"fallback \(level)")
        check(color("小红",heading)==red && color("小蓝",heading)==blue,"two accents \(level)")
        check(color("小红",disabled)==fallback && color("小蓝",disabled)==fallback,"toggle \(level)")
        check((attr(.font,"小红",heading) as? UIFont)?.pointSize == size,"heading size \(level)")
        check(AssistantTextColors.plain(src)==hashes+" "+expected,"preserve heading Markdown \(level)")
        let stream = MarkdownDocumentParser.Stream()
        for n in hashes.count+2...src.count {
            let part = render(String(src.prefix(n)),live,stream:stream)
            check(!part.string.contains("{") && !part.string.contains("}"), "heading leak \(level) \(n) \(part.string)")
        }
        check(render(src,live,stream:stream).isEqual(to:heading),"heading completion \(level)")
        check(render(hashes+" "+expected,on).isEqual(to:disabled),"untagged \(level)")
    }
    let special = render("## {{color:pink:晚安}} (*´▽`*) $x^2$ `a_b`",on)
    check(special.string=="晚安 (*´▽`*) \u{FFFC} a_b" && color("a_b",special)==large,"mixed heading")
    check(attr(.attachment,"\u{FFFC}",special) != nil,"heading math")

    let list = render("- \(style)\n- 早安",on)
    check(color("晚安",list) != base && color("早安",list)==base && !list.string.contains("{{"),"list")
    let link = render("{{color:blue:[地址](https://example.org) `代码` 重点}}",on)
    check(attr(.link,"地址",link) != nil && color("地址",link)==base && color("代码",link)==base, "link & code priority")
    check(color("重点",link) != base, "beside link")
    let multi = render("{{color:green:甲}}{{color:red:乙}}丙",on)
    check(multi.string=="甲乙丙" && color("甲",multi) != color("乙",multi) && color("丙",multi)==base, "adjacent")
    check(render("前{{color:pink:没写完",on).string=="前没写完","cancel")
    check(render("前{{color:pink:没写完",live).string=="前没写完","visible during stream")
    check(render("前{{color:pink:没写完",on).attribute(.foregroundColor,at:1,effectiveRange:nil) as? UIColor == base,"cancel plain")
    let message = ChatMessage(conversationID:UUID(),role:.assistant,text:simple)
    check(!message.textForReading.contains("{{color:") && message.textForReading.contains("`foo`"), "reading")
    check(ChatMessage(conversationID:UUID(),role:.user,text:raw).textForReading==raw, "user copy")
    check(message.text==simple, "raw storage")
    var settings = UserPreferences()
    check(!settings.aiTextColorsEnabled, "default off")
    settings.aiTextColorsEnabled=true
    settings.assistantChatTextColorARGB=0xAA665544
    settings.assistantLargeHeadingColorARGB=0xFDAABBCC
    let data=try! JSONEncoder().encode(settings)
    var old=try! JSONSerialization.jsonObject(with:data) as! [String:Any]
    old.removeValue(forKey:"aiTextColorsEnabled")
    let decoded=try! JSONDecoder().decode(UserPreferences.self,from:JSONSerialization.data(withJSONObject:old))
    check(!decoded.aiTextColorsEnabled && decoded.assistantChatTextColorARGB==0xAA665544 && decoded.assistantLargeHeadingColorARGB==0xFDAABBCC,"upgrade")
    check((try? JSONDecoder().decode(UserPreferences.self,from:data))?.aiTextColorsEnabled == true,"persistence")
    let long = String(repeating:"一段中文，加上\(style)和 **粗体**。 ",count:110)
    let a = render(long,on), b = render(long,off)
    check(a.string == b.string && !a.string.contains("{{"),"long wrapping")
    let area = CGSize(width:301,height:100000)
    let options: NSStringDrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
    let boundsA = a.boundingRect(with:area,options:options,context:nil)
    let boundsB = b.boundingRect(with:area,options:options,context:nil)
    // Match UnifiedSelectableProseText's layout stack. Record the separate
    // Foundation bounding rectangle for comparison, including fractional width.
    func layout(_ text:NSAttributedString, width:CGFloat) -> (height: CGFloat, starts: [Int]) {
        let storage = NSTextStorage(attributedString:text)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width:width,height:CGFloat.greatestFiniteMagnitude))
        layout.allowsNonContiguousLayout = false
        container.lineFragmentPadding = 0
        container.lineBreakMode = .byWordWrapping
        container.widthTracksTextView = false
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        layout.ensureLayout(for:container)
        var starts:[Int]=[]
        layout.enumerateLineFragments(forGlyphRange:layout.glyphRange(for:container)) { _,_,_,range,_ in
            starts.append(layout.characterIndexForGlyph(at:range.location))
        }
        return (ceil(layout.usedRect(for:container).maxY),starts)
    }
    let streamed = render(long,live,stream:MarkdownDocumentParser.Stream())
    var sizes = [[String:Any]]()
    for w in [269,301,327,354,402,598,747] {
        let normal = layout(b,width:CGFloat(w)), tint = layout(a,width:CGFloat(w)), growing = layout(streamed,width:CGFloat(w))
        sizes.append(["width":w,"normal":normal.height,"tint":tint.height,"stream":growing.height,
                      "lines":[normal.starts.count,tint.starts.count,growing.starts.count],
                      "firstOffsetDifference":zip(normal.starts,tint.starts).first(where:{$0.0 != $0.1}).map{[$0.0,$0.1]} ?? []])
        check(normal == tint, "TextKit lines or height \(w)")
        check(growing == tint, "stream completion \(w)")
    }
    let noInk = NSMutableAttributedString(attributedString:a)
    noInk.addAttribute(.foregroundColor,value:base,range:NSRange(location:0,length:noInk.length))
    check(noInk.isEqual(to:b),"attributes other than foreground")
    let collision = "&#xE04C; \(style)"
    check(render(collision,on).string == render("&#xE04C; 晚安",nil).string, "entity collision")
    let formula = render("题目 {{color:green:结果 $x^2$ 正确}}。",on)
    check(attr(.attachment,"\u{FFFC}",formula) != nil && color("正确",formula) != base,"mixed expression")
    return ["checks":checks,"fails":fails,"foundation":[boundsA.width,boundsA.height,boundsB.width,boundsB.height],"layout":sizes]
}
