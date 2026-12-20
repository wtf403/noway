import Foundation

/// One short prompt shown by the home-screen memory widget.
///
/// Suggestions are static and local: the widget only needs a title, a hint and
/// a symbol, never an archive read or a network request.
public struct MemorySuggestion: Identifiable, Hashable, Sendable {
    public let id: String
    /// The main line, for example "В этот день".
    public let title: String
    /// A shorter second line, for example "Окно в прошлое".
    public let hint: String
    /// An SF Symbol name that fits the prompt.
    public let symbol: String

    public init(id: String, title: String, hint: String, symbol: String) {
        self.id = id
        self.title = title
        self.hint = hint
        self.symbol = symbol
    }
}

/// Picks one of a few static widget suggestions from the date alone.
///
/// The rotation is deterministic, so a widget timeline reload on the same day
/// shows the same prompt and the tests can pin exact dates.
public enum MemorySuggestionPlanner {
    public static let suggestions: [MemorySuggestion] = [
        MemorySuggestion(
            id: "on-this-day",
            title: "В этот день",
            hint: "Окно в прошлое",
            symbol: "clock.arrow.circlepath"
        ),
        MemorySuggestion(
            id: "record",
            title: "Запишите 5 секунд",
            hint: "Одно окно — одно воспоминание",
            symbol: "record.circle"
        ),
        MemorySuggestion(
            id: "window",
            title: "Окно на память",
            hint: "Наклоните телефон",
            symbol: "rectangle.on.rectangle"
        ),
        MemorySuggestion(
            id: "archive",
            title: "Год назад",
            hint: "Откройте архив",
            symbol: "photo.stack"
        ),
    ]

    /// The suggestion for a calendar day, rotating daily through
    /// ``suggestions`` and repeating after the list wraps.
    public static func suggestion(
        for date: Date,
        calendar: Calendar = .current
    ) -> MemorySuggestion {
        let day = calendar.ordinality(of: .day, in: .year, for: date) ?? 1
        let index = ((day - 1) % suggestions.count + suggestions.count) % suggestions.count
        return suggestions[index]
    }
}
