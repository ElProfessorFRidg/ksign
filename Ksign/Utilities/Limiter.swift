//
//  Limiter.swift
//  Ksign
//

/// Lets a few heavy jobs run at once; the next ones wait for their turn, first
/// come first served.
actor Limiter {
	private let _limit: Int
	private var _running = 0
	private var _waiting: [CheckedContinuation<Void, Never>] = []
	
	init(_ limit: Int) {
		_limit = limit
	}
	
	/// Each call must be followed by one `leave`.
	func enter() async {
		if _running < _limit {
			_running += 1
		} else {
			await withCheckedContinuation { _waiting.append($0) }
		}
	}
	
	func leave() {
		if _waiting.isEmpty {
			_running -= 1
		} else {
			// The place goes straight to the next one.
			_waiting.removeFirst().resume()
		}
	}
}
