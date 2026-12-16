import Foundation

/// Keeps one presentation per offer. CarPlay reports when a dismissal completes before the next alert is attempted.
final class CarRouteChoiceAlerts {
  private let now: () -> TimeInterval
  private let present: (CarRouteChoice, TimeInterval) -> Bool
  private let dismiss: () -> Void
  private let accept: (CarRouteChoice) -> Void
  private var offer: CarRouteChoice?
  private var shown: CarRouteChoice?
  private var lastToken: String?
  private var deadline: TimeInterval = 0
  private var expiry: Timer?
  private var canTake = false
  private var dismissing = false
  private var visible = true

  init(
    now: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 },
    present: @escaping (CarRouteChoice, TimeInterval) -> Bool,
    dismiss: @escaping () -> Void,
    accept: @escaping (CarRouteChoice) -> Void
  ) {
    self.now = now
    self.present = present
    self.dismiss = dismiss
    self.accept = accept
  }

  deinit { expiry?.invalidate() }

  func update(_ offer: CarRouteChoice?) {
    self.offer = offer
    refresh()
  }

  func refresh() {
    guard visible, !dismissing else { return }
    let time = now()
    if let shown = shown {
      if shown != offer || time >= deadline { dismissShown() }
      return
    }
    guard let offer = offer, offer.token != lastToken else { return }
    let duration = min(10, Double(offer.expiresAt) / 1000 - time)
    guard duration > 0, present(offer, duration) else { return }
    shown = offer
    lastToken = offer.token
    deadline = time + duration
    canTake = true
    let timer = Timer(timeInterval: duration, repeats: false) { [weak self] timer in
      if let self = self, self.expiry === timer { self.dismissShown() }
    }
    expiry = timer
    RunLoop.main.add(timer, forMode: .common)
  }

  func setVisible(_ visible: Bool) {
    guard visible != self.visible else { return }
    self.visible = visible
    if visible {
      refresh()
    } else {
      lastToken = nil
      if shown != nil && !dismissing { dismissShown() }
    }
  }

  /// CarPlay dismisses the alert when either action is pressed.
  func choose(_ choice: CarRouteChoice, take: Bool) {
    guard canTake, shown == choice, offer == choice, now() < deadline else { return }
    canTake = false
    if take { accept(choice) }
  }

  func didDismiss() {
    expiry?.invalidate()
    expiry = nil
    shown = nil
    canTake = false
    dismissing = false
    refresh()
  }

  private func dismissShown() {
    expiry?.invalidate()
    expiry = nil
    canTake = false
    dismissing = true
    dismiss()
  }
}
