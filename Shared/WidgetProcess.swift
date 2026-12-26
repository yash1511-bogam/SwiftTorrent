import Foundation
import notify

/// Lets go of a widget process that an update has left behind.
///
/// macOS keeps the widget extension running while the app is replaced. The old process goes on drawing, but
/// its pictures carry the old build number, so macOS rejects them and every widget is black until the Mac
/// restarts. The new app announces itself when it opens, and an extension that has been replaced ends, so
/// macOS starts the new one.
enum WidgetProcess {
  private static let notificationName = "app.bitrig.swirl.launched"
  /// The build this process was started from. It has to be read before an update can replace the file.
  private static let runningBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String

  /// Whether another build is now where this one was. False while the file can't be read, such as halfway
  /// through an update.
  static func isReplaced(running: String?, bundle: URL) -> Bool {
    guard let running, let data = try? Data(contentsOf: bundle.appending(path: "Contents/Info.plist")),
      let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
      let installed = info["CFBundleVersion"] as? String
    else { return false }
    return installed != running
  }

  /// Called by the app when it opens.
  static func announceLaunch() {
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(notificationName as CFString), nil, nil, true)
  }

  /// Called by the extension when it starts. An extension may have no main run loop to deliver
  /// notifications, so this listens on a queue of its own.
  static func watchForUpdates() {
    _ = runningBuild
    _ = observation
  }

  private static let observation: Int32 = {
    var token: Int32 = 0
    notify_register_dispatch(notificationName, &token, .global(qos: .utility)) { _ in endIfReplaced() }
    return token
  }()

  /// Called by the extension before it draws, in case it missed the announcement.
  static func endIfReplaced() {
    if isReplaced(running: runningBuild, bundle: Bundle.main.bundleURL) { exit(0) }
  }
}
