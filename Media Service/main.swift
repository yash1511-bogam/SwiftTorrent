import Foundation
import MediaKit

// macOS starts this helper when the app first needs it, and it quits when the app disconnects.
let delegate = MediaServiceListener()
let listener = NSXPCListener.service()
listener.delegate = delegate
listener.resume()
