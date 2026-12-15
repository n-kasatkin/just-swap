import Testing
@testable import JustSwapCore

@Suite("Multi-provider menu bar")
struct MultiMenuBarTests {
    @Test func pinInactiveAccountShowsIt() {
        var vis = MenuBarAccountVisibility()
        let key = MenuBarAccountVisibility.key(provider: .antigravity, email: "work@example.com")

        #expect(!vis.isVisible(key: key, isActive: false, followActive: true))

        vis.setVisible(key: key, visible: true, isActive: false, followActive: true)
        let roundTripped = MenuBarAccountVisibility(pinnedJSON: vis.pinnedJSON, hiddenJSON: vis.hiddenJSON)

        #expect(roundTripped.isVisible(key: key, isActive: false, followActive: true))
        #expect(roundTripped.isVisible(key: key, isActive: false, followActive: false))
    }

    @Test func hideActiveAccountOverridesFollowActive() {
        var vis = MenuBarAccountVisibility()
        let key = MenuBarAccountVisibility.key(provider: .claude, email: "main@example.com")

        #expect(vis.isVisible(key: key, isActive: true, followActive: true))

        vis.setVisible(key: key, visible: false, isActive: true, followActive: true)
        let roundTripped = MenuBarAccountVisibility(pinnedJSON: vis.pinnedJSON, hiddenJSON: vis.hiddenJSON)

        #expect(!roundTripped.isVisible(key: key, isActive: true, followActive: true))
    }

    @Test func composeMultiClaudeAndAntigravity() {
        let items = MenuBarItems(logo: false, account: true, fiveHour: true, sevenDay: false)
        let entries = [
            MenuBarEntry(
                provider: .claude,
                accountKey: "claude:work@example.com",
                shortName: "work",
                primaryFiveHour: 42.0,
                primarySevenDay: 18.0,
                isActive: true
            ),
            MenuBarEntry(
                provider: .antigravity,
                accountKey: "antigravity:gem@example.com",
                shortName: "gem",
                primaryFiveHour: 35.0,
                primarySevenDay: 20.0,
                secondaryFiveHour: 80.0,
                secondarySevenDay: 50.0,
                isActive: true
            ),
        ]

        let geminiFirst = StatusTitle.composeMulti(items, entries: entries, showAntigravity3P: false)
        #expect(geminiFirst == StatusTitle(
            logo: false,
            text: "work · 42% · gem · 35%",
            segments: [
                .init(provider: .claude, text: "work · 42%"),
                .init(provider: .antigravity, text: "gem · 35%"),
            ]
        ))

        let with3P = StatusTitle.composeMulti(items, entries: entries, showAntigravity3P: true)
        #expect(with3P == StatusTitle(
            logo: false,
            text: "work · 42% · gem · G 35% / 3P 80%",
            segments: [
                .init(provider: .claude, text: "work · 42%"),
                .init(provider: .antigravity, text: "gem · G 35% / 3P 80%"),
            ]
        ))
    }

    @Test func composeMultiEmptyFallsBackToLogo() {
        let items = MenuBarItems(logo: false, account: true, fiveHour: true, sevenDay: true)
        let title = StatusTitle.composeMulti(items, entries: [], showAntigravity3P: true)
        #expect(title == StatusTitle(logo: true, text: nil))
    }
}
