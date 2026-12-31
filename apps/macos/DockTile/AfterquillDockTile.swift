import AppKit

/// Draws the chosen icon while Afterquill is not running. The Dock loads this from
/// Contents/PlugIns, so the signed app bundle is never modified.
@objc(AfterquillDockTile)
final class AfterquillDockTile: NSObject, NSDockTilePlugIn {
    private var tile: NSDockTile?
    private var observer: NSObjectProtocol?
    private var shownImage: String?

    func setDockTile(_ dockTile: NSDockTile?) {
        if let observer { DistributedNotificationCenter.default().removeObserver(observer) }
        observer = nil
        tile = dockTile
        shownImage = nil
        // Contents/PlugIns/AfterquillDockTile.docktileplugin -> Afterquill.app
        let app = Bundle(for: Self.self).bundleURL
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard dockTile != nil, let appID = Bundle(url: app)?.bundleIdentifier else { return }
        observer = DistributedNotificationCenter.default().addObserver(
            forName: DockIcon.changedNotification(appID: appID), object: nil, queue: .main
        ) { [weak self] _ in self?.refresh(appID) }
        refresh(appID)
    }

    private func refresh(_ appID: String) {
        guard let tile else { return }
        let id = appID as CFString
        CFPreferencesAppSynchronize(id)
        let name = DockIcon.imageName(
            theme: CFPreferencesCopyAppValue(DockIcon.themeKey as CFString, id) as? String,
            finish: CFPreferencesCopyAppValue(DockIcon.finishKey as CFString, id) as? String)
        guard name != shownImage else { return }
        if let name {
            // Keep the current icon if an update is replacing the app right now.
            guard let url = Bundle(for: Self.self).url(forResource: name, withExtension: "png"),
                  let image = NSImage(contentsOf: url) else { return }
            let view = NSImageView(frame: NSRect(origin: .zero, size: tile.size))
            view.imageScaling = .scaleProportionallyUpOrDown
            view.image = image
            tile.contentView = view
        } else {
            tile.contentView = nil
        }
        shownImage = name
        tile.display()
    }
}
