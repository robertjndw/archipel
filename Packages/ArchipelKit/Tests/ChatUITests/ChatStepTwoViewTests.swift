import ACPKit
@testable import ChatUI
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@Suite
struct DockNoticeTests {
    private let info = ChatAgentNotice(severity: .info, title: "Switched models")
    private let warning = ChatAgentNotice(severity: .warning, title: "Near the limit", description: "")
    private let error = ChatAgentNotice(severity: .error, title: "Offline", description: "Try again later")

    @Test func theChatsOwnNoticeGoesFirstAndTheAgentsWait() {
        let (shown, waiting) = DockNotice.current(chatNotice: "Can't change effort.", agentNotices: [info, warning])
        #expect(shown?.source == .chat)
        #expect(shown?.title == "Can't change effort.")
        #expect(waiting == 2)
    }

    @Test func theNewestAgentNoticeShowsWithTheRestWaiting() {
        let (shown, waiting) = DockNotice.current(chatNotice: nil, agentNotices: [info, warning, error])
        #expect(shown?.source == .agent(error.id))
        #expect(shown?.description == "Try again later")
        #expect(waiting == 2)
        #expect(DockNotice.current(chatNotice: nil, agentNotices: []).shown == nil)
    }

    @Test func anEmptyDescriptionIsNone() {
        #expect(DockNotice.current(chatNotice: nil, agentNotices: [warning]).shown?.description == nil)
    }

    @Test func errorsStayAndTheRestLeaveByThemselves() {
        func lifetime(_ notice: ChatAgentNotice) -> Duration? {
            DockNotice.current(chatNotice: nil, agentNotices: [notice]).shown?.lifetime
        }
        #expect(lifetime(info) == .seconds(6))
        #expect(lifetime(warning) == .seconds(10))
        #expect(lifetime(error) == nil)
        #expect(lifetime(ChatAgentNotice(severity: .unknown("debug"), title: "x")) == .seconds(6))
        #expect(DockNotice.current(chatNotice: "x", agentNotices: []).shown?.lifetime == .seconds(6))
    }

    @Test func aNewMessageIsANewNotice() {
        let first = DockNotice.current(chatNotice: "One", agentNotices: []).shown
        let second = DockNotice.current(chatNotice: "Two", agentNotices: []).shown
        #expect(first?.id != second?.id)
    }
}

@Suite
struct CommandHintTests {
    private let commands = [
        AvailableCommand(name: "review", description: "Review", inputHint: "branch or path"),
        AvailableCommand(name: "/init", description: "Set up", inputHint: "  "),
        AvailableCommand(name: "compact", description: "Compact"),
    ]

    @Test func theHintShowsWhileTheDraftIsExactlyTheInsertedCommand() {
        #expect(SlashCommands.inputHint(for: "/review ", in: commands) == "branch or path")
        #expect(SlashCommands.inputHint(for: SlashCommands.insertion(for: commands[0]), in: commands) == "branch or path")
    }

    @Test func anythingTypedAfterTheCommandHidesIt() {
        #expect(SlashCommands.inputHint(for: "/review m", in: commands) == nil)
        #expect(SlashCommands.inputHint(for: "/review  ", in: commands) == nil)
        #expect(SlashCommands.inputHint(for: "/review", in: commands) == nil)
        #expect(SlashCommands.inputHint(for: "", in: commands) == nil)
    }

    @Test func commandsWithoutAHintShowNone() {
        #expect(SlashCommands.inputHint(for: "/compact ", in: commands) == nil)
        #expect(SlashCommands.inputHint(for: "/init ", in: commands) == nil)
        #expect(SlashCommands.inputHint(for: "/unknown ", in: commands) == nil)
    }
}

@Suite
struct PlanPresentationTests {
    @Test func aMarkdownPlanIsTitledByItsFirstHeading() {
        #expect(PlanProgress.title(ofMarkdown: "Intro line\n\n## Release checklist\n\n1. Tag") == "Release checklist")
        #expect(PlanProgress.title(ofMarkdown: "# Plan:  Fix login  ") == "Plan:  Fix login")
    }

    @Test func withoutAHeadingTheFirstLineIsTheTitle() {
        #expect(PlanProgress.title(ofMarkdown: "\n\n  **Fix the login form**\n- step") == "Fix the login form")
        #expect(PlanProgress.title(ofMarkdown: "Just do it") == "Just do it")
        #expect(PlanProgress.title(ofMarkdown: " \n ") == nil)
        #expect(PlanProgress.title(ofMarkdown: "#") == nil)
    }

    @Test func progressCountsDoneStepsAndFindsTheCurrentOne() {
        let progress = PlanProgress(entries: [
            PlanEntry(content: "a", status: .completed),
            PlanEntry(content: "b", status: .pending),
            PlanEntry(content: "c", status: .inProgress),
        ])
        #expect(progress.completed == 1)
        #expect(progress.current?.content == "c")
        #expect(PlanProgress(entries: []).fraction == 0)
    }
}

@Suite
struct ToolCallImageTests {
    @Test func imagesCountAsDetails() {
        let call = ToolCall(
            toolCallId: "1", title: "Screenshot", kind: .other, status: .completed,
            content: [.content(.image(data: "iVBORw0KGgo=", mimeType: "image/png")), .content(.image(data: "", mimeType: "image/png"))]
        )
        #expect(call.images == [ToolCallImage(data: "iVBORw0KGgo=", mimeType: "image/png")])
        #expect(call.hasDetails)
        #expect(!ToolCall(toolCallId: "2", title: "Nothing", kind: .other, status: .completed).hasDetails)
    }

    @Test func theToolsNameStandsInForAMissingTitle() {
        var call = ToolCall(toolCallId: "1", title: "", kind: .other, status: .completed)
        #expect(call.displayTitle() == "Tool")
        call.toolName = "mcp__simulator__screenshot"
        #expect(call.displayTitle() == "mcp__simulator__screenshot")
        // A title the agent gave still wins.
        call.title = "Take a screenshot"
        #expect(call.displayTitle() == "Take a screenshot")
    }

    @Test func thumbnailsFitTheSquareWithoutGrowing() {
        #expect(ToolImageThumbnailView.displaySize(for: CGSize(width: 2880, height: 1800), zoom: 1) == CGSize(width: 240, height: 150))
        #expect(ToolImageThumbnailView.displaySize(for: CGSize(width: 32, height: 32), zoom: 1) == CGSize(width: 32, height: 32))
        #expect(ToolImageThumbnailView.displaySize(for: CGSize(width: 480, height: 960), zoom: 1.5) == CGSize(width: 180, height: 360))
        #expect(ToolImageThumbnailView.displaySize(for: .zero, zoom: 1) == .zero)
    }

    /// A 2x1 PNG, as base64.
    private static let png: String = {
        let context = CGContext(
            data: nil, width: 2, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return (data as Data).base64EncodedString()
    }()

    @Test func aPNGDecodesWithItsSize() throws {
        let thumbnail = try #require(ToolImageCache.thumbnail(of: ToolCallImage(data: Self.png, mimeType: "image/png")))
        #expect(thumbnail.pixelSize == CGSize(width: 2, height: 1))
        #expect(ToolImageCache.thumbnail(of: ToolCallImage(data: "bm90IGFuIGltYWdl", mimeType: "image/png")) == nil)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func anImageIsDecodedOnceOffTheMainThread() async throws {
        let record = Locked((runs: 0, onMain: false))
        let cache = ToolImageCache { key in
            record.withLock {
                $0.runs += 1
                $0.onMain = $0.onMain || Thread.isMainThread
            }
            return ToolImageCache.thumbnail(of: key)
        }
        let image = ToolCallImage(data: Self.png, mimeType: "image/png")
        let first = cache.entry(for: image)
        #expect(first === cache.entry(for: image))
        try await waitUntil("the image is decoded") {
            if case .ready = first.state { true } else { false }
        }
        #expect(cache.decodesStarted == 1)
        #expect(record.withLock { $0.runs } == 1)
        #expect(!record.withLock { $0.onMain })
    }
}
