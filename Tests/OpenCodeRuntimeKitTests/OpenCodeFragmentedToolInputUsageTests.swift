import XCTest
// Deliberately NOT `@testable`: these tests make the same calls as the README's
// "Assembling fragmented tool input" example, so they must compile for an ordinary consumer.
import OpenCodeRuntimeKit

final class OpenCodeFragmentedToolInputUsageTests: XCTestCase {
	private typealias Assembler = OpenCodePartialToolInputAssembler

	private let a = OpenCodePartialToolInputAssembler.Key(sessionID: "ses_a", toolCallID: "call_1")
	private let b = OpenCodePartialToolInputAssembler.Key(sessionID: "ses_b", toolCallID: "call_1")

	/// Keep the calls and values in step with the README example.
	func testSessionsSharingAToolCallIDAssembleIndependently() {
		var assembler = Assembler()

		assertAccumulated(assembler.ingestClassified(
			key: a, toolName: "bash", rawInput: ["command": "ls"], textFragment: "a1 ", status: "pending"))
		assertAccumulated(assembler.ingestClassified(
			key: b, toolName: "edit", rawInput: ["path": "/b"], textFragment: "b1 ", status: "pending"))
		XCTAssertEqual(assembler.metrics.openCalls, 2, "a shared tool call ID must not join two sessions")

		guard case .terminal(let first) = assembler.ingestClassified(
			key: a, toolName: nil, rawInput: ["command": "pwd"], textFragment: "a2", status: "completed"
		) else { return XCTFail("the first terminal status must return the assembled call") }
		XCTAssertEqual(first.key, a)
		XCTAssertEqual(first.toolName, "bash")
		XCTAssertEqual(first.mergedInputJSON, #"{"command":"pwd"}"#)
		XCTAssertEqual(first.appendedText, "a1 a2")
		XCTAssertEqual(first.conflictingSnapshotCount, 1)
		XCTAssertEqual(first.updateCount, 2)

		guard case .lateUpdate = assembler.ingestClassified(
			key: a, toolName: nil, rawInput: nil, textFragment: "a3", status: "in_progress"
		) else { return XCTFail("a fragment after finalization must be reported as late") }
		XCTAssertEqual(assembler.metrics.openCalls, 1, "a late fragment must not reopen its call")

		guard case .terminal(let second) = assembler.ingestClassified(
			key: b, toolName: nil, rawInput: nil, textFragment: "b2", status: "completed"
		) else { return XCTFail("the other session's call must still be open") }
		XCTAssertEqual(second.key, b)
		XCTAssertEqual(second.toolName, "edit")
		XCTAssertEqual(second.mergedInputJSON, #"{"path":"/b"}"#)
		XCTAssertEqual(second.appendedText, "b1 b2")
		XCTAssertEqual(second.conflictingSnapshotCount, 0)
		XCTAssertEqual(second.updateCount, 2)

		var expected = Assembler.Metrics()
		expected.finalized = 2
		expected.lateUpdates = 1
		expected.conflicts = 1
		XCTAssertEqual(assembler.metrics, expected)
	}

	/// The cap is shared by all sessions, but evicting one session's call must leave the
	/// other session's call with the same ID untouched.
	func testEvictionWithASharedToolCallIDOnlyClosesTheLeastRecentlyUpdatedSession() {
		var assembler = Assembler(maxOpenCalls: 2)
		let c = Assembler.Key(sessionID: "ses_c", toolCallID: "call_1")

		assertAccumulated(assembler.ingestClassified(
			key: a, toolName: "bash", rawInput: nil, textFragment: "a1 ", status: nil))
		assertAccumulated(assembler.ingestClassified(
			key: b, toolName: "edit", rawInput: nil, textFragment: "b1", status: nil))
		// Updating `a` again leaves `b` as the least recently updated call.
		assertAccumulated(assembler.ingestClassified(
			key: a, toolName: nil, rawInput: nil, textFragment: "a2 ", status: nil))
		assertAccumulated(assembler.ingestClassified(
			key: c, toolName: "read", rawInput: nil, textFragment: nil, status: nil))

		let evicted = assembler.drainEvictedCalls()
		XCTAssertEqual(evicted.map(\.key), [b])
		XCTAssertEqual(evicted.first?.appendedText, "b1")
		XCTAssertEqual(evicted.first?.isIncomplete, true)

		// The provider still finishes `b`; its result was already surfaced as incomplete.
		guard case .duplicateTerminal = assembler.ingestClassified(
			key: b, toolName: nil, rawInput: nil, textFragment: "b2", status: "completed"
		) else { return XCTFail("a terminal status after eviction must not produce a second result") }

		guard case .terminal(let survivor) = assembler.ingestClassified(
			key: a, toolName: nil, rawInput: nil, textFragment: "a3", status: "completed"
		) else { return XCTFail("evicting one session must leave the other session's call open") }
		XCTAssertEqual(survivor.appendedText, "a1 a2 a3")
		XCTAssertFalse(survivor.isIncomplete)

		var expected = Assembler.Metrics()
		expected.openCalls = 1
		expected.finalized = 2
		expected.expired = 1
		expected.duplicateTerminals = 1
		XCTAssertEqual(assembler.metrics, expected)
	}

	private func assertAccumulated(
		_ outcome: OpenCodePartialToolInputAssembler.IngestOutcome,
		file: StaticString = #filePath,
		line: UInt = #line
	) {
		guard case .accumulated = outcome else {
			return XCTFail("expected .accumulated, got \(outcome)", file: file, line: line)
		}
	}
}
