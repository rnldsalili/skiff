import Foundation
import os

/// Helps a finger hit what it means. The phone says where its pointer is as soon as a finger touches it, so the answer is there before the tap ends and no click ever waits.
final class Touch {
  /// Where a tap landed instead of where it was. With the number of the click, because the phone may have moved on.
  var onLanding: (_ point: CGPoint, _ number: Int) -> Void = { _, _ in }
  /// Where text now goes, and whether that is because the user tapped it.
  var onText: (_ place: CGRect, _ isTapped: Bool) -> Void = { _, _ in }

  private let outline: Outline
  private let queue = DispatchQueue(label: "app.skiff.touch", qos: .userInteractive)
  private struct State { var isOn = false, turn = 0, aimed: (at: CGPoint, aim: Aim)?, keys = 0, isWatching = false }
  private let state = OSAllocatedUnfairLock(uncheckedState: State())
  private var last: (from: CGPoint, to: CGPoint)? // only on the input queue, like everything that is called from there
  private var sent = CGRect.null // only on the queue

  init(outline: Outline) { self.outline = outline }

  func set(_ isOn: Bool) { state.withLockUnchecked { $0 = State(isOn: isOn, turn: $0.turn + 1, isWatching: $0.isWatching) } }

  func aim(at point: CGPoint, reach: Double) {
    let turn = state.withLockUnchecked { state in state.turn += 1; state.aimed = nil; return state.isOn ? state.turn : nil }
    guard let turn, reach.isFinite else { return }
    queue.async { [self] in
      guard state.withLockUnchecked({ $0.turn == turn }) else { return }
      let aim = outline.aim(at: point, reach: reach)
      state.withLockUnchecked { if $0.turn == turn { $0.aimed = (point, aim) } }
    }
  }

  /// Where the button goes down. Only a finger's tap is ever bent, and a double tap stays on the spot of its first.
  func down(at point: CGPoint, isTap: Bool, clicks: Int, number: Int) -> CGPoint {
    let first = last
    last = nil
    let (isOn, aimed) = state.withLockUnchecked { state in
      state.turn += 1
      defer { state.aimed = nil }
      return (state.isOn, state.aimed)
    }
    guard isOn, isTap else { return point }
    let aim = aimed.flatMap { $0.at == point ? $0.aim : nil } ?? .exact
    let spot = clicks > 1 ? first.flatMap { $0.from == point ? $0.to : nil } ?? point : aim.landing ?? point
    last = (point, spot)
    if spot != point { onLanding(spot, number) }
    if !aim.isOnControl { lookForText(at: spot, turn: state.withLockUnchecked { $0.turn }, after: [0.06, 0.15, 0.3, 0.5]) }
    return spot
  }

  /// Where it goes up again, which must be the same place or the click would turn into a drag.
  func up(at point: CGPoint) -> CGPoint { last.flatMap { $0.from == point ? $0.to : nil } ?? point }

  /// The app needs a moment to move the keyboard to what was tapped.
  private func lookForText(at point: CGPoint, turn: Int, after waits: [Double]) {
    guard let wait = waits.first else { return }
    queue.asyncAfter(deadline: .now() + wait) { [weak self] in
      guard let self, state.withLockUnchecked({ $0.isOn && $0.turn == turn }) else { return }
      guard let text = outline.text(), text.field.insetBy(dx: -4, dy: -4).contains(point) else { return lookForText(at: point, turn: turn, after: Array(waits.dropFirst())) }
      say(text, isTapped: true)
    }
  }

  private func say(_ text: TextPlace, isTapped: Bool) {
    let place = text.caret ?? text.field
    guard isTapped || place != sent else { return }
    sent = place
    onText(place, isTapped)
  }

  func typed() {
    let isFirst = state.withLockUnchecked { state in
      guard state.isOn else { return false }
      state.keys += 1
      defer { state.isWatching = true }
      return !state.isWatching
    }
    if isFirst { watch(after: 0.08) }
  }

  /// Several keys share one look. After the last one follows another, for apps that take longer to move the caret.
  private func watch(after wait: Double, isLast: Bool = false) {
    let keys = state.withLockUnchecked { $0.keys }
    queue.asyncAfter(deadline: .now() + wait) { [weak self] in
      guard let self else { return }
      if state.withLockUnchecked({ $0.isOn }), let text = outline.text() { say(text, isTapped: false) }
      let (isDone, hasMore) = state.withLockUnchecked { state in
        let hasMore = state.keys != keys, isDone = !state.isOn || isLast && !hasMore
        if isDone { state.isWatching = false }
        return (isDone, hasMore)
      }
      if !isDone { watch(after: hasMore ? 0.15 : 0.3, isLast: !hasMore) }
    }
  }
}
