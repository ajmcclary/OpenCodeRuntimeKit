import Foundation

/// Stateful fragmented tool-input assembly keyed by provider session ID + tool call ID
/// (NOW-2). OpenCode can emit an initial `tool_call` followed by incremental
/// `tool_call_update` frames; this assembler merges them deterministically:
///
/// - structured fields merge last-writer-wins per top-level key;
/// - protocol-defined text fragments append in arrival order;
/// - conflicting field values are counted; the latest wins and the earlier value is dropped;
/// - finalize happens exactly once on terminal status;
/// - duplicate terminal updates and post-terminal (late) updates are counted, not merged;
/// - the number of open calls is bounded: least-recently-touched calls are expired beyond
///   the cap, and `expireAll` handles turn end/cancel/process exit.
///
/// The assembler knows nothing about the transport. The caller decodes each frame, passes
/// the fields in arrival order, and decides when a session or turn has ended; there is no
/// timer, so an open call never expires merely because time has passed.
///
/// This is a value type: every copy assembles independently. Keep one instance per ordered
/// stream of updates and serialize its mutations, for example inside the actor that reads
/// the connection.
///
/// The cap covers open calls only. The size of a single call's input is not limited, evicted
/// calls are held until ``drainEvictedCalls()``, and keys of finalized calls are retained so
/// that late frames can be recognized. Use a new assembler when the connection or process it
/// follows is replaced.
public struct OpenCodePartialToolInputAssembler: Sendable {
	/// Identifies one tool call. Both parts must match exactly, so two sessions that use the
	/// same tool call ID assemble, finalize, and expire independently.
	///
	/// Do not reuse a key for another call in the same assembler. Frames for a finalized key
	/// are reported as duplicate or late for as long as the assembler retains that key.
	public struct Key: Hashable, Sendable {
		/// The provider's session ID, compared verbatim.
		public let sessionID: String
		/// The provider's tool call ID. It needs to be unique only within `sessionID`.
		public let toolCallID: String

		public init(sessionID: String, toolCallID: String) {
			self.sessionID = sessionID
			self.toolCallID = toolCallID
		}
	}

	/// How an assembled call ended.
	public enum TerminalState: String, Hashable, Sendable {
		/// The provider reported `completed`.
		case completed
		/// The provider reported `failed` or `error`.
		case failed
		/// The provider reported `cancelled` or `canceled`.
		case cancelled
		/// No terminal status was seen before the call was expired by the caller or evicted
		/// by the open-call cap. The input may be missing fragments.
		case expired
	}

	/// The one final result for a call. Check ``isIncomplete`` before treating the input as
	/// what the tool actually received.
	public struct AssembledCall: Hashable, Sendable {
		/// The session and tool call this result belongs to.
		public let key: Key
		/// The first non-empty tool name supplied for the call, or nil if there was none.
		/// Later names do not replace it.
		public let toolName: String?
		/// Deterministically merged structured input, JSON-serialized with sorted keys.
		///
		/// Nil when no fields were supplied (an empty object counts as none), or when any
		/// field's final value could not be represented as JSON. In the second case the whole
		/// document is withheld rather than returned without that field.
		public let mergedInputJSON: String?
		/// Every text fragment joined in arrival order with no separator; empty if there were
		/// none. Text is kept apart from ``mergedInputJSON`` and is never parsed as JSON.
		public let appendedText: String
		/// How many times a field arrived with a value different from the one already held.
		/// Counted per field, so one update can add more than one.
		public let conflictingSnapshotCount: Int
		/// Number of updates merged into this call, including the terminal one. Late and
		/// duplicate frames are not included.
		public let updateCount: Int
		/// How the call ended.
		public let terminalState: TerminalState
		/// True when the call expired without a protocol terminal state — the caller must
		/// surface an explicit incomplete-input state, never a fabricated final input.
		public var isIncomplete: Bool { terminalState == .expired }
	}

	/// Counters across every session this assembler has seen. ``openCalls`` is a current
	/// level; the others only increase. For per-call figures use ``AssembledCall``.
	public struct Metrics: Hashable, Sendable {
		/// Calls that have started and not yet been finalized.
		public var openCalls: Int = 0
		/// Calls finalized in any state, including the ones counted by ``expired``.
		public var finalized: Int = 0
		/// Terminal statuses, or explicit `finalize` calls, for an already finalized key.
		public var duplicateTerminals: Int = 0
		/// Non-terminal updates received for an already finalized key.
		public var lateUpdates: Int = 0
		/// Calls finalized as ``TerminalState/expired``, whether by the caller or by the cap.
		public var expired: Int = 0
		/// Field conflicts across all calls. See ``AssembledCall/conflictingSnapshotCount``.
		public var conflicts: Int = 0

		/// Creates metrics with every counter at zero.
		public init() {}
	}

	/// One merged input field, stored in a genuinely `Sendable` form.
	///
	/// The assembler is a public `Sendable` value type, so it cannot STORE the
	/// `[String: Any]` it ingests — `Any` carries no concurrency guarantee, and
	/// the values arriving from the wire are Foundation reference types
	/// (`NSString`/`NSNumber`/`NSArray`/`NSDictionary`). Each field is therefore
	/// normalized at ingest into its canonical JSON encoding, which is a `Data`
	/// value: the assembler becomes genuinely sendable rather than
	/// asserted-sendable, and no `@unchecked` conformance is needed.
	///
	/// The encoding is exactly the byte sequence the conflict comparison already
	/// computed (`["v": value]` serialized with `.sortedKeys`), so
	/// conflict detection is unchanged; the final document is rebuilt by
	/// decoding these values and handing the object back to `JSONSerialization`,
	/// so key ordering and escaping stay owned by Foundation.
	enum Field: Sendable {
		/// `JSONSerialization` output for `["v": value]` with `.sortedKeys`.
		case json(Data)
		/// The value is not JSON-representable (a non-JSON type, or a non-finite
		/// number). Deliberately NOT `Equatable`: an unrepresentable value is
		/// never equivalent to anything, including another unrepresentable value
		/// — which is what the previous `jsonEquivalent` did, since it returned
		/// `false` whenever either side failed to serialize.
		case unrepresentable
	}

	private struct OpenCall: Sendable {
		var toolName: String?
		var mergedInput: [String: Field] = [:]
		var appendedText = ""
		var conflictingSnapshotCount = 0
		var updateCount = 0
		var lastTouchOrdinal: UInt64 = 0
	}

	/// Counters accumulated since this value was created. A copy of the assembler carries
	/// the counts so far, then counts separately.
	public private(set) var metrics = Metrics()
	private var openCalls: [Key: OpenCall] = [:]
	/// Keys of recently finalized calls, used to reject late frames. Bounded: see
	/// `rememberFinalized(_:)`.
	private var finalizedKeys: Set<Key> = []
	/// The same keys as a ring buffer in finalization order; once full,
	/// `oldestFinalizedIndex` is the next slot to replace.
	private var finalizedOrder: [Key] = []
	private var oldestFinalizedIndex = 0
	private static let minimumFinalizedKeyLimit = 4096
	private var touchCounter: UInt64 = 0
	private let maxOpenCalls: Int
	/// Calls expired by the capacity bound, pending pickup via `drainEvictedCalls()`.
	/// Eviction is a real incomplete-input disposition, not silent bookkeeping: the
	/// caller must surface each evicted call exactly once.
	private var pendingEvictedCalls: [AssembledCall] = []

	/// Creates an empty assembler.
	///
	/// - Parameter maxOpenCalls: The most calls that may stay open at once, shared by all
	///   sessions. Defaults to 64; values below 1 are treated as 1. When a non-terminal
	///   update opens a call beyond the cap, the least recently updated call is evicted,
	///   whichever session it belongs to. Collect it with ``drainEvictedCalls()``.
	public init(maxOpenCalls: Int = 64) {
		self.maxOpenCalls = max(1, maxOpenCalls)
	}

	/// Classified outcome of one ingested payload. Production normalization uses this
	/// to suppress duplicate-terminal and late-after-terminal frames (counted, never
	/// re-emitted downstream); the optional-returning `ingest` keeps the simpler API
	/// for fixtures.
	///
	/// Late frames are recognized for the most recently finalized calls: the last 4096 across
	/// all sessions, or `maxOpenCalls` if that is larger. A frame for an older call is treated
	/// as the start of a new call.
	public enum IngestOutcome {
		/// The update was merged and the call is still open. Merging it may have evicted
		/// another call; see ``OpenCodePartialToolInputAssembler/drainEvictedCalls()``.
		case accumulated
		/// The update was merged and ended the call. This is the only time the result is
		/// returned, so the caller must keep or forward it.
		case terminal(AssembledCall)
		/// A terminal status for a call that was already finalized. Its payload was ignored.
		/// This includes the provider's real terminal status arriving after an expiry.
		case duplicateTerminal
		/// A non-terminal update for a call that was already finalized. Its payload was
		/// ignored.
		case lateUpdate
	}

	/// Feeds one tool_call / tool_call_update payload. Returns the assembled call when the
	/// update carries the call's first terminal status, nil otherwise.
	///
	/// Nil does not say whether the payload was merged or ignored. Use
	/// ``ingestClassified(key:toolName:rawInput:textFragment:status:)`` when that matters;
	/// the parameters and merge rules are the same.
	public mutating func ingest(
		key: Key,
		toolName: String?,
		rawInput: [String: Any]?,
		textFragment: String?,
		status: String?
	) -> AssembledCall? {
		if case .terminal(let assembled) = ingestClassified(
			key: key,
			toolName: toolName,
			rawInput: rawInput,
			textFragment: textFragment,
			status: status
		) {
			return assembled
		}
		return nil
	}

	/// Feeds one payload and reports the classified outcome.
	///
	/// Call this in arrival order: nothing is reordered or deduplicated, so a repeated text
	/// fragment is appended again. An update for an unseen key opens the call, even if that
	/// update is not the initial `tool_call`. A terminal update's own payload is merged
	/// before the call is finalized.
	///
	/// - Parameters:
	///   - key: The session and tool call the payload belongs to.
	///   - toolName: The tool name if this payload has one. The first non-empty name is kept.
	///   - rawInput: Structured input fields, or nil if absent. Each top-level field replaces
	///     the previous value for that field; nested objects are replaced whole, not merged.
	///     Fields missing from this payload keep their earlier value.
	///   - textFragment: Text to append, or nil if absent. Pass only the new fragment, not a
	///     cumulative snapshot.
	///   - status: The provider's status. `completed`, `failed`, `error`, `cancelled`, and
	///     `canceled` are terminal, ignoring case. Nil and any other value, including an
	///     unrecognized one, leave the call open.
	/// - Returns: Whether the payload was merged, ended the call, or was ignored.
	public mutating func ingestClassified(
		key: Key,
		toolName: String?,
		rawInput: [String: Any]?,
		textFragment: String?,
		status: String?
	) -> IngestOutcome {
		if finalizedKeys.contains(key) {
			let normalizedStatus = status?.lowercased()
			if normalizedStatus == "completed" || normalizedStatus == "failed"
				|| normalizedStatus == "error" || normalizedStatus == "cancelled" || normalizedStatus == "canceled" {
				metrics.duplicateTerminals += 1
				return .duplicateTerminal
			}
			metrics.lateUpdates += 1
			return .lateUpdate
		}

		touchCounter += 1
		var call = openCalls[key] ?? OpenCall()
		call.updateCount += 1
		call.lastTouchOrdinal = touchCounter
		if let toolName, !toolName.isEmpty {
			call.toolName = call.toolName ?? toolName
		}
		if let rawInput {
			for (field, value) in rawInput {
				let encoded = Self.encodeField(value)
				if let existing = call.mergedInput[field],
					!Self.fieldsEquivalent(existing, encoded) {
					call.conflictingSnapshotCount += 1
					metrics.conflicts += 1
				}
				call.mergedInput[field] = encoded
			}
		}
		if let textFragment, !textFragment.isEmpty {
			call.appendedText += textFragment
		}
		openCalls[key] = call
		metrics.openCalls = openCalls.count

		let terminal: TerminalState?
		switch status?.lowercased() {
		case "completed": terminal = .completed
		case "failed", "error": terminal = .failed
		case "cancelled", "canceled": terminal = .cancelled
		default: terminal = nil
		}

		if let terminal {
			if let assembled = finalize(key: key, state: terminal) {
				return .terminal(assembled)
			}
			return .accumulated
		}

		enforceCapacityBound()
		return .accumulated
	}

	/// Finalizes one open call. Idempotent: a second finalize returns nil.
	///
	/// Use this when the host learns the outcome from something other than a status update.
	///
	/// - Parameters:
	///   - key: The call to finalize.
	///   - state: The state to record. Pass ``TerminalState/expired`` if the input may be
	///     incomplete.
	/// - Returns: The assembled call, or nil if the key is not open. Nil for an already
	///   finalized key adds to ``Metrics/duplicateTerminals``; nil for a key the
	///   assembler does not recognize changes nothing, and that key can still be opened later.
	public mutating func finalize(key: Key, state: TerminalState) -> AssembledCall? {
		guard let call = openCalls.removeValue(forKey: key) else {
			if finalizedKeys.contains(key) {
				metrics.duplicateTerminals += 1
			}
			return nil
		}
		rememberFinalized(key)
		metrics.finalized += 1
		metrics.openCalls = openCalls.count
		if state == .expired {
			metrics.expired += 1
		}
		return AssembledCall(
			key: key,
			toolName: call.toolName,
			mergedInputJSON: Self.serializeSorted(call.mergedInput),
			appendedText: call.appendedText,
			conflictingSnapshotCount: call.conflictingSnapshotCount,
			updateCount: call.updateCount,
			terminalState: state
		)
	}

	/// Remembers a finalized key, forgetting the oldest one when the limit is reached. The
	/// limit is never below `maxOpenCalls`, so `expireAll()` cannot forget part of its own batch.
	private mutating func rememberFinalized(_ key: Key) {
		finalizedKeys.insert(key)
		let limit = max(Self.minimumFinalizedKeyLimit, maxOpenCalls)
		guard finalizedOrder.count >= limit else {
			finalizedOrder.append(key)
			return
		}
		finalizedKeys.remove(finalizedOrder[oldestFinalizedIndex])
		finalizedOrder[oldestFinalizedIndex] = key
		oldestFinalizedIndex = (oldestFinalizedIndex + 1) % limit
	}

	/// Expires every open call (turn end, cancellation, process exit). Each expired call
	/// is returned with an explicit incomplete-input state.
	///
	/// Calls the cap has already evicted are not included; also call ``drainEvictedCalls()``.
	///
	/// - Returns: The expired calls ordered by session ID, then tool call ID; empty if none
	///   were open.
	public mutating func expireAll() -> [AssembledCall] {
		let keys = openCalls.keys.sorted { lhs, rhs in
			(lhs.sessionID, lhs.toolCallID) < (rhs.sessionID, rhs.toolCallID)
		}
		return keys.compactMap { finalize(key: $0, state: .expired) }
	}

	/// Expires open calls for one session only. Other sessions' calls stay open, even those
	/// with the same tool call IDs.
	///
	/// Calls the cap has already evicted are not included; also call ``drainEvictedCalls()``,
	/// which returns evictions for every session. The session ID itself is not retired: a new
	/// tool call ID can still be opened in it.
	///
	/// - Parameter sessionID: The session whose open calls should expire.
	/// - Returns: The expired calls ordered by tool call ID; empty if none were open.
	public mutating func expireSession(_ sessionID: String) -> [AssembledCall] {
		let keys = openCalls.keys
			.filter { $0.sessionID == sessionID }
			.sorted { $0.toolCallID < $1.toolCallID }
		return keys.compactMap { finalize(key: $0, state: .expired) }
	}

	private mutating func enforceCapacityBound() {
		while openCalls.count > maxOpenCalls {
			guard let oldest = openCalls.min(by: { $0.value.lastTouchOrdinal < $1.value.lastTouchOrdinal })?.key else {
				return
			}
			if let evicted = finalize(key: oldest, state: .expired) {
				pendingEvictedCalls.append(evicted)
			}
		}
	}

	/// Returns (and clears) the calls the capacity bound expired since the last drain.
	/// Each evicted call carries the explicit incomplete-input state exactly once.
	///
	/// Eviction happens while another call's update is being ingested and is not reported by
	/// that update's outcome, so drain after each ingest, or at least before discarding the
	/// assembler.
	///
	/// - Returns: Evicted calls from all sessions, oldest eviction first.
	public mutating func drainEvictedCalls() -> [AssembledCall] {
		let evicted = pendingEvictedCalls
		pendingEvictedCalls = []
		return evicted
	}

	/// Normalizes one ingested value into its canonical, sendable encoding.
	///
	/// `isValidJSONObject` applies the same per-value rules to `["v": value]`
	/// that it applies to the whole merged object, so a value that cannot be
	/// encoded here is exactly a value that would have made the whole-object
	/// serialization fail.
	static func encodeField(_ value: Any) -> Field {
		let wrapper: [String: Any] = ["v": value]
		guard JSONSerialization.isValidJSONObject(wrapper),
			let data = try? JSONSerialization.data(withJSONObject: wrapper, options: [.sortedKeys])
		else { return .unrepresentable }
		return .json(data)
	}

	/// Conflict comparison. An unrepresentable value is never equivalent — not
	/// even to another unrepresentable value.
	static func fieldsEquivalent(_ lhs: Field, _ rhs: Field) -> Bool {
		guard case .json(let lhsData) = lhs, case .json(let rhsData) = rhs else { return false }
		return lhsData == rhsData
	}

	/// Decodes a stored field back to a JSON value for document assembly.
	///
	/// KNOWN DIVERGENCE — negative zero. Serializing at ingest and decoding here
	/// is value-preserving for every shape reachable from a decoded wire payload
	/// except `-0.0`: it emits as `-0`, which carries no `.` or exponent and so
	/// re-parses as an *integer* zero, re-emitting as `0`. Before this type
	/// stored per-field `Data`, the original value survived to a single
	/// end-of-life serialization and `-0` was preserved.
	///
	/// Splicing the stored canonical bytes would preserve it, but that would
	/// require reimplementing `JSONSerialization`'s `.sortedKeys` collation,
	/// which is not byte order — a far larger wire risk than the one it fixes.
	/// Pinned by `testNegativeZeroIsTheOneKnownRoundTripDivergence()`.
	static func decodeField(_ field: Field) -> Any? {
		guard case .json(let data) = field,
			let wrapper = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
		else { return nil }
		return wrapper["v"]
	}

	/// Rebuilds the merged document. A single unrepresentable field yields nil,
	/// matching the whole-object `isValidJSONObject` check below.
	static func serializeSorted(_ fields: [String: Field]) -> String? {
		guard !fields.isEmpty else { return nil }
		var object: [String: Any] = [:]
		object.reserveCapacity(fields.count)
		for (name, field) in fields {
			guard let value = decodeField(field) else { return nil }
			object[name] = value
		}
		return serializeSorted(object)
	}

	static func serializeSorted(_ object: [String: Any]) -> String? {
		guard !object.isEmpty,
			JSONSerialization.isValidJSONObject(object),
			let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
		else { return nil }
		return String(data: data, encoding: .utf8)
	}
}
