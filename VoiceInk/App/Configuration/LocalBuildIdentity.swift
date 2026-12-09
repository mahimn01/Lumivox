#if LOCAL_BUILD
    import Foundation

    /// Storage namespace for the personal "Lumivox" build (Application Support folder and Keychain service).
    ///
    /// This is a fixed literal rather than `Bundle.main.bundleIdentifier` on purpose: if a build setting ever went
    /// wrong and this build ran with the official bundle id, a derived value would point straight at the official
    /// app's data folder and Keychain items. A literal can never collide with them.
    /// It keeps the id from when the app was called "VoiceInk Local", so the renamed app keeps the same data.
    enum LocalBuildIdentity {
        static let namespace = "com.mahimn.VoiceInkLocal"

        /// The app's name as the user sees it ("Lumivox"), read from the built Info.plist so VoiceInkLocal.xcconfig
        /// stays the one place that sets it. Display only: no path, defaults key or Keychain item comes from it.
        static var displayName: String {
            Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Lumivox"
        }
    }
#endif
