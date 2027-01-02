import AppKit

// MARK: - Toast

/// Notices stack above the column dots. A batch Undo stays available beside other actions.
extension NiruxShellView {
    /// Long enough to read it; an error a little longer.
    static func toastDuration(for message: String, tone: ToastView.Tone) -> TimeInterval {
        min(6, 2.5 + Double(message.count) * 0.04) + (tone == .error ? 1 : 0)
    }

    func presentToast(_ message: String, tone: ToastView.Tone, duration: TimeInterval? = nil, wraps: Bool = false) {
        toastGeneration += 1
        let generation = toastGeneration
        // A new one, one fading out or the same message again comes in;
        // another message on screen just replaces the text.
        let comesIn = toast == nil || toast?.alphaValue == 0 || toast?.message == message
        let toast = toast ?? ToastView()
        self.toast = toast
        toast.show(message, tone: tone, wraps: wraps)
        // Above whatever was added since.
        addSubview(toast, positioned: .above, relativeTo: nil)
        layoutToast()
        if comesIn { animateToast(toast, appearing: true) }
        toastShownAt = ProcessInfo.processInfo.systemUptime
        let priority: NSAccessibilityPriorityLevel = tone == .error ? .high : .medium
        NSAccessibility.post(
            element: window ?? toast,
            notification: .announcementRequested,
            userInfo: [.announcement: message, .priority: priority.rawValue]
        )
        let delay = duration ?? Self.toastDuration(for: message, tone: tone)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, generation == self.toastGeneration else { return }
            self.dismissToast()
        }
    }

    /// The next key or click in the window puts it away (NiruxApp's
    /// interceptors, which see the keys a terminal consumes): it sits over
    /// the bottom of the columns, an agent's prompt. Not in its first half
    /// second: one that came unasked (a diff that ended, a list read off
    /// the main thread) would vanish under a key already on its way.
    func dismissToastOnInput() {
        guard ProcessInfo.processInfo.systemUptime - toastShownAt > Self.toastInputGrace else { return }
        dismissToast()
    }

    static let toastInputGrace: TimeInterval = 0.5

    /// Fades it out, unless it already is.
    func dismissToast() {
        guard let toast, toast.alphaValue > 0 else { return }
        toastGeneration += 1
        let generation = toastGeneration
        animateToast(toast, appearing: false)
        // Not in the animation's completion: a locked screen holds it back.
        DispatchQueue.main.asyncAfter(deadline: .now() + ToastView.fadeDuration) { [weak self, weak toast] in
            guard let self, generation == self.toastGeneration, let toast, toast === self.toast else { return }
            toast.removeFromSuperview()
            self.toast = nil
        }
    }

    // MARK: - Banner

    /// Shows `message` with its buttons (see ActionBanner) for
    /// `ActionBanner.duration`, in place of the one showing.
    func presentBanner(_ message: String, actions: [ActionBanner.Action]) {
        bannerGeneration += 1
        let generation = bannerGeneration
        squadBannerID = nil
        let banner = banner ?? ActionBanner()
        self.banner = banner
        banner.show(message, actions: actions)
        banner.onClose = { [weak self] in self?.dismissBanner() }
        addSubview(banner, positioned: .above, relativeTo: nil)
        bannerShownAt = ProcessInfo.processInfo.systemUptime
        layoutToast()
        NSAccessibility.post(
            element: window ?? banner,
            notification: .announcementRequested,
            userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue]
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + ActionBanner.duration) { [weak self] in
            guard let self, generation == self.bannerGeneration, generation != self.leftTextGeneration else { return }
            self.dismissBanner()
        }
    }

    /// Says what just went, with "Undo" while it shows.
    func presentUndo(_ message: String, undo: @escaping @MainActor () -> Void) {
        presentBanner(message, actions: [ActionBanner.Action(title: Self.undoTitle) { [weak self] _ in
            self?.dismissBanner()
            undo()
        }])
        undoGeneration = bannerGeneration
    }

    /// An Undo shows: a banner the user didn't cause waits for it to go.
    var showsUndo: Bool { undoGeneration == bannerGeneration }

    static let undoTitle = "Undo"

    func dismissBanner() {
        guard let banner else { return }
        if leftTextGeneration == bannerGeneration { leftTexts = [] }
        bannerGeneration += 1
        banner.removeFromSuperview()
        self.banner = nil
        squadBannerID = nil
        layoutToast()
        if let arrival = arrivalAfterUndo {
            arrivalAfterUndo = nil
            presentSpaceArrival(workspaceID: arrival)
        }
        presentLeftText()
        showSquadArrival()
    }

    /// A click in the window elsewhere than on the banner puts it away, not
    /// in its first half second (a click already on its way).
    func dismissBannerOnClick(_ event: NSEvent) {
        guard let banner, ProcessInfo.processInfo.systemUptime - bannerShownAt > Self.toastInputGrace else { return }
        let point = banner.convert(event.locationInWindow, from: nil)
        if !banner.bounds.contains(point) { dismissBanner() }
    }

    /// Over the column dots and the status bar, centered on the viewport,
    /// above the banner when one shows. `relayout` passes the frames it is
    /// moving them to.
    func layoutToast(_ frames: ChromeFrames? = nil) {
        let viewportFrame = frames?.viewport ?? viewportRestFrame
        var bottom = max(
            frames?.statusBar.maxY ?? (statusBar.isHidden ? 0 : statusBar.frame.maxY),
            frames?.indicator.maxY ?? columnIndicator.frame.maxY
        )
        for banner in [finishedCloseUndo?.banner, banner].compactMap({ $0 }) {
            banner.frame = banner.frame(centeredIn: NSRect(x: viewportFrame.minX, y: bottom, width: viewportFrame.width, height: 0))
            banner.needsLayout = true
            bottom = banner.frame.maxY - ToastView.bottomGap / 2
        }
        guard let toast else { return }
        toast.frame = toast.frame(centeredIn: NSRect(x: viewportFrame.minX, y: bottom, width: viewportFrame.width, height: 0))
        toast.needsLayout = true
    }

    private func animateToast(_ toast: ToastView, appearing: Bool) {
        toast.alphaValue = appearing ? 1 : 0
        guard let layer = toast.layer else { return }
        guard animatesInterface, !sideEffects.reducesMotion() else {
            layer.removeAnimation(forKey: "toast")
            return
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = appearing ? 0 : 1
        fade.toValue = appearing ? 1 : 0
        let rise = CABasicAnimation(keyPath: "transform.translation.y")
        rise.fromValue = appearing ? -ToastView.rise : 0
        rise.toValue = appearing ? 0 : ToastView.rise
        let group = CAAnimationGroup()
        group.animations = [fade, rise]
        group.duration = ToastView.fadeDuration
        group.timingFunction = CAMediaTimingFunction(name: appearing ? .easeOut : .easeIn)
        layer.add(group, forKey: "toast")
    }
}
