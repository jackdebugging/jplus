import Foundation

/// A Confluence page shown under Daily Priorities, in sidebar order: Standup,
/// whose days are dated sections of the page, shown as Daily Priorities
/// shows its day pages; and Product Questions, one checklist edited as a day
/// is. Each is found by its title until another page is chosen by its link.
nonisolated enum ChecklistPage: String, CaseIterable, Hashable, Sendable {
    case standup, productQuestions

    /// The page's title in Confluence, searched for when none is chosen.
    var confluenceTitle: String {
        switch self {
        case .productQuestions: "Product Questions"
        case .standup: "Standup"
        }
    }

    var sidebarTitle: String {
        switch self {
        case .productQuestions: "Product Qs"
        case .standup: "Standup"
        }
    }

    var systemImage: String {
        switch self {
        case .productQuestions: "questionmark.bubble"
        case .standup: "figure.stand"
        }
    }

    /// Where the chosen page's link is kept, per account.
    var storageKey: String {
        switch self {
        case .productQuestions: "productQuestionsPageURL"
        case .standup: "standupPageURL"
        }
    }

    /// What one checklist item is called in messages and buttons.
    var itemName: String {
        switch self {
        case .productQuestions: "question"
        case .standup: "topic"
        }
    }

    /// The items, in "Paste the link to the page that lists …" (Product Questions).
    var itemsDescription: String {
        switch self {
        case .productQuestions: "the questions"
        case .standup: "the standup topics"
        }
    }

    var emptyText: String {
        switch self {
        case .productQuestions: "No questions yet."
        case .standup: "No topics yet."
        }
    }

    var loadingText: String {
        switch self {
        case .productQuestions: "Loading product questions…"
        case .standup: "Loading standup…"
        }
    }
}
