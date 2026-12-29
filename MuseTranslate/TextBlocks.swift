import Foundation

/// 一段要翻译的文字：可能是菜单里的一行短词，
/// 也可能是多行英文合并成的整段（整段送翻译，语序才不会被切碎）。
struct TextBlock: Identifiable {
    var id: String { text }
    /// 合并后的英文全文（送翻译的就是它）
    var text: String
    /// 组成这一段的原始 OCR 行（从上到下）
    var lines: [OCRItem]
    var isParagraph: Bool { lines.count > 1 }
    /// 段落顶部位置（Vision 坐标，y 大在上），排序用
    var topY: Double { lines.map { $0.boxY + $0.boxH }.max() ?? 0 }
}

/// OCR 行的过滤与段落合并（build 13）。
///
/// 真机反馈：复杂英文逐行翻译太蹩脚——一句话跨三行被切成三段分别译，
/// 语序全乱；悬浮窗套娃区域的碎片文字也被 OCR 出来塞满面板。
/// 这里先过滤碎片/重复，再把相邻的长文本行合并成段整段翻译。
/// 合并规则保守：菜单列表的短行保持逐行，只合并看起来像正文段落的行。
enum TextBlocks {

    /// 过滤 + 合并，返回按屏幕从上到下排好的段落。
    static func makeBlocks(from items: [OCRItem]) -> [TextBlock] {
        let lines = filteredLines(items)
        var blocks: [TextBlock] = []
        for line in lines {
            if let last = blocks.last,
               canMerge(previous: last, next: line) {
                blocks[blocks.count - 1] = TextBlock(
                    text: join(last.text, line.text),
                    lines: last.lines + [line])
            } else {
                blocks.append(TextBlock(text: cleaned(line.text), lines: [line]))
            }
        }
        return blocks
    }

    /// 截图对照模式逐行贴标签用：只要过滤后的行，不合并。
    static func filteredLines(_ items: [OCRItem]) -> [OCRItem] {
        // 按屏幕从上到下、同一行从左到右排序。
        let sorted = items.sorted {
            let topA = $0.boxY + $0.boxH, topB = $1.boxY + $1.boxH
            if abs(topA - topB) > 0.01 { return topA > topB }
            return $0.boxX < $1.boxX
        }
        var kept: [OCRItem] = []
        var seenNormalized = Set<String>()
        for item in sorted {
            let text = cleaned(item.text)
            guard isMeaningful(text) else { continue }
            let norm = normalized(text)
            guard seenNormalized.insert(norm).inserted else { continue }
            kept.append(OCRItem(text: text, boxX: item.boxX, boxY: item.boxY,
                                boxW: item.boxW, boxH: item.boxH))
        }
        // 套娃小窗里的文字是整屏文字的缩小重复版，OCR 出来常是
        // 某完整行的子串片段、且字号明显更小。只丢这种「被更长一行
        // 包含 + 字号小一截」的片段；正文里重复出现的日期等短尾行
        // 字号正常，不误删。
        let norms = kept.map { normalized($0.text) }
        return kept.enumerated().filter { index, item in
            let norm = norms[index]
            guard norm.count >= 6 else { return true }
            return !kept.enumerated().contains { otherIndex, other in
                otherIndex != index
                    && norms[otherIndex].count > norm.count + 4
                    && norms[otherIndex].contains(norm)
                    && item.boxH < 0.75 * other.boxH
            }
        }.map(\.element)
    }

    // MARK: - 过滤规则

    /// 太短、纯符号数字、已经是中文的（多半是套娃里译文标签被再识别）
    /// 都不显示。系统词表里的短词（如 Siri、Wi-Fi）保留。
    private static func isMeaningful(_ text: String) -> Bool {
        if SystemGlossary.lookup(text) != nil { return true }
        let letters = text.filter { $0.isLetter }
        guard letters.count >= 2 else { return false }
        // 中文比英文还多：这是已经翻译好的内容或套娃碎片，不用再译。
        let cjk = text.unicodeScalars.filter {
            (0x4E00...0x9FFF).contains($0.value)
        }.count
        let latin = text.unicodeScalars.filter {
            (0x41...0x5A).contains($0.value) || (0x61...0x7A).contains($0.value)
        }.count
        if cjk > latin { return false }
        // 字母占比太低（乱码、纯数字符号混排）丢掉。
        let nonSpace = text.filter { !$0.isWhitespace }.count
        if nonSpace > 0, Double(letters.count) / Double(nonSpace) < 0.5 {
            return false
        }
        // 自己面板的标题被套娃拍到时不显示。
        if text.contains("缪斯翻译") { return false }
        return true
    }

    // MARK: - 合并规则

    /// 两行能不能并成一段：只合并正文式长行，菜单短行永不合并。
    private static func canMerge(previous block: TextBlock, next line: OCRItem) -> Bool {
        guard let prevLine = block.lines.last else { return false }
        // 段落别无限长：最多 6 行、600 字符。
        guard block.lines.count < 6, block.text.count < 600 else { return false }
        // 两行都得是「长文本行」：词数或字符数够多、宽度够宽。
        // 菜单项、按钮、标题短行不满足，保持逐行。
        guard isLongLine(prevLine) || block.isParagraph,
              isLongLine(line) || isContinuation(line, after: prevLine)
        else { return false }
        // 系统词表命中的是菜单项，不并。
        guard SystemGlossary.lookup(prevLine.text) == nil,
              SystemGlossary.lookup(line.text) == nil else { return false }
        // 字号相近（行高比 0.7~1.4），标题和正文不并。
        let ratio = line.boxH / max(prevLine.boxH, 0.001)
        guard ratio > 0.7, ratio < 1.4 else { return false }
        // 左边缘大致对齐（同一栏正文），或下一行是续行缩进。
        guard abs(line.boxX - prevLine.boxX) < 0.09
                || abs(line.boxX - block.lines[0].boxX) < 0.09 else { return false }
        // 垂直间距：上一行底边到下一行顶边的空隙要小（同段行距），
        // 空隙大说明是新段落/新区块；重叠说明是左右并排的两栏，不并。
        let gap = prevLine.boxY - (line.boxY + line.boxH)
        let lineHeight = max(prevLine.boxH, line.boxH)
        guard gap > -0.4 * lineHeight, gap < 0.7 * lineHeight else { return false }
        return true
    }

    private static func isLongLine(_ item: OCRItem) -> Bool {
        let words = item.text.split(separator: " ").count
        return (words >= 4 || item.text.count >= 25) && item.boxW > 0.3
    }

    /// 段落最后一行常是短尾巴（如 "December 31."），
    /// 上一行是长行且这一行小写/数字开头时按续行处理。
    private static func isContinuation(_ line: OCRItem, after prev: OCRItem) -> Bool {
        guard isLongLine(prev) else { return false }
        guard let first = line.text.first else { return false }
        return first.isLowercase || first.isNumber
    }

    /// 两行拼成一句：行尾连字符去掉直接拼，其余加空格。
    private static func join(_ a: String, _ b: String) -> String {
        if a.hasSuffix("-"), let before = a.dropLast().last, before.isLetter {
            return String(a.dropLast()) + b
        }
        return a + " " + b
    }

    private static func cleaned(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    /// 去重用归一化：小写、去标点、压空格。
    private static func normalized(_ text: String) -> String {
        let lowered = text.lowercased()
        let kept = lowered.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0 == " "
        }
        return String(String.UnicodeScalarView(kept))
            .split(separator: " ").joined(separator: " ")
    }
}
