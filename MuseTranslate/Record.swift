import Foundation
import SwiftData

@Model
final class TranslationRecord {
    var chinese: String
    var english: String
    var createdAt: Date
    /// "zh2en" 说中文出英文 / "en2zh" 英文翻中文
    var direction: String

    init(chinese: String, english: String, direction: String = "zh2en", createdAt: Date = .now) {
        self.chinese = chinese
        self.english = english
        self.direction = direction
        self.createdAt = createdAt
    }
}
