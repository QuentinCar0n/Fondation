import Foundation
import Testing
@testable import FondationKit

@Suite struct ToolActivityLabelsTests {
    @Test func claudePrefixAndStatusPickTheForm() {
        #expect(ToolActivity.label(name: "mcp__fondation-browser__preview_status", status: "running") == "Getting preview browser status")
        #expect(ToolActivity.label(name: "preview_status", status: "completed") == "Got preview browser status")
        #expect(ToolActivity.label(name: "preview_set_appearance", status: "in_progress") == "Setting preview browser appearance")
        #expect(ToolActivity.label(name: "preview_recording_stop", status: "running") == "Stopping recording the preview browser")
        #expect(ToolActivity.label(name: "device_list", status: "error") == "Failed to list simulators and emulators")
        #expect(ToolActivity.label(name: "media_send", status: "completed") == "Sent media")
        #expect(ToolActivity.label(name: "list_scheduled_tasks", status: "denied") == "Declined to list scheduled tasks")
        #expect(ToolActivity.label(name: "fondation_thread_transfer", status: "interrupted") == "Stopped using chat transfers")
    }

    @Test func previewActReadsItsAction() {
        #expect(ToolActivity.label(name: "preview_act", summary: #"{"action":"hover","locator":"aria-ref=e3"}"#, status: "running") == "Hovering in the preview browser")
        #expect(ToolActivity.label(name: "preview_act", summary: #"{"action": "drag","x":1}"#, status: "completed") == "Dragged in the preview browser")
        #expect(ToolActivity.label(name: "preview_act", summary: #"{"action":"click"}"#, status: "running") == "Using the preview browser")
    }

    @Test func unknownToolsKeepTheirName() {
        #expect(ToolActivity.label(name: "mcp__github__create_issue_comment", status: "running") == nil)
        #expect(ToolActivity.bareName("mcp__fondation__t3_thread_send") == "fondation_thread_send")
        #expect(ToolActivity.bareName("Bash") == "Bash")
    }
}
