import XCTest
import OpenCodeRuntimeKit

/// The assembler remembers finalized keys so it can reject late frames. These tests pin that
/// the memory is bounded and what a frame does on either side of the bound.
final class OpenCodeFinalizedToolCallRetentionTests: XCTestCase {
	private typealias Assembler = OpenCodePartialToolInputAssembler

	private let retainedKeyLimit = 4096

	func testCompletedCallsDoNotGrowStoredStateWithoutBound() {
		var assembler = Assembler()
		complete(10_000, in: "ses_1", prefix: "first", with: &assembler)
		let afterFirstBatch = storedElementCount(assembler)
		complete(10_000, in: "ses_1", prefix: "second", with: &assembler)

		XCTAssertEqual(assembler.metrics.finalized, 20_000)
		XCTAssertEqual(
			storedElementCount(assembler), afterFirstBatch,
			"completing more calls must not keep adding stored elements")
	}

	func testLateFramesAreRejectedUntilTheKeyIsDropped() {
		var assembler = Assembler()
		let key = Assembler.Key(sessionID: "ses_1", toolCallID: "call_1")
		complete(key, with: &assembler)
		complete(retainedKeyLimit - 1, in: "ses_1", prefix: "other", with: &assembler)

		guard case .lateUpdate = ingest(key, text: "late", status: nil, with: &assembler) else {
			return XCTFail("the oldest retained key must still reject a late fragment")
		}
		guard case .duplicateTerminal = ingest(key, text: nil, status: "completed", with: &assembler) else {
			return XCTFail("the oldest retained key must still reject a duplicate terminal")
		}

		// One more finalized call drops the oldest key; a frame for it then opens a new call.
		complete(1, in: "ses_1", prefix: "last", with: &assembler)
		guard case .accumulated = ingest(key, text: "stray", status: nil, with: &assembler) else {
			return XCTFail("a frame for a dropped key must open a new call")
		}
		let expired = assembler.expireAll()
		XCTAssertEqual(expired.map(\.key), [key])
		XCTAssertEqual(expired.first?.appendedText, "stray", "nothing from the first call may leak into the new one")
		XCTAssertEqual(expired.first?.isIncomplete, true)
	}

	func testDroppingAKeyLeavesTheSameCallIDInAnotherSessionRejected() {
		var assembler = Assembler()
		let dropped = Assembler.Key(sessionID: "ses_a", toolCallID: "call_1")
		let retained = Assembler.Key(sessionID: "ses_b", toolCallID: "call_1")
		complete(dropped, with: &assembler)
		complete(retained, with: &assembler)
		complete(retainedKeyLimit - 1, in: "ses_c", prefix: "other", with: &assembler)

		guard case .accumulated = ingest(dropped, text: "x", status: nil, with: &assembler) else {
			return XCTFail("the oldest key must have been dropped")
		}
		guard case .lateUpdate = ingest(retained, text: "x", status: nil, with: &assembler) else {
			return XCTFail("the other session's key must still be retained")
		}
	}

	/// With a larger open-call cap, expiring everything at once must not forget part of the
	/// batch it just returned.
	func testExpiringMoreCallsThanTheDefaultLimitRetainsTheWholeBatch() {
		let count = retainedKeyLimit + 100
		var assembler = Assembler(maxOpenCalls: count)
		for index in 0..<count {
			_ = ingest(.init(sessionID: "ses_1", toolCallID: "call_\(index)"), text: "x", status: nil, with: &assembler)
		}
		let expired = assembler.expireAll()
		XCTAssertEqual(expired.count, count)

		for call in expired {
			_ = ingest(call.key, text: "late", status: nil, with: &assembler)
		}
		XCTAssertEqual(assembler.metrics.lateUpdates, count)
		XCTAssertEqual(assembler.metrics.openCalls, 0)
	}

	// MARK: - Helpers

	private func ingest(
		_ key: OpenCodePartialToolInputAssembler.Key, text: String?, status: String?,
		with assembler: inout OpenCodePartialToolInputAssembler
	) -> OpenCodePartialToolInputAssembler.IngestOutcome {
		assembler.ingestClassified(key: key, toolName: nil, rawInput: nil, textFragment: text, status: status)
	}

	private func complete(
		_ key: OpenCodePartialToolInputAssembler.Key, with assembler: inout OpenCodePartialToolInputAssembler
	) {
		_ = ingest(key, text: nil, status: "completed", with: &assembler)
	}

	private func complete(
		_ count: Int, in sessionID: String, prefix: String,
		with assembler: inout OpenCodePartialToolInputAssembler
	) {
		for index in 0..<count {
			complete(.init(sessionID: sessionID, toolCallID: "\(prefix)_\(index)"), with: &assembler)
		}
	}

	/// Total elements across every stored collection, so the test does not depend on how the
	/// retained keys are represented.
	private func storedElementCount(_ assembler: OpenCodePartialToolInputAssembler) -> Int {
		Mirror(reflecting: assembler).children.reduce(0) { total, child in
			total + ((child.value as? any Collection)?.count ?? 0)
		}
	}
}
