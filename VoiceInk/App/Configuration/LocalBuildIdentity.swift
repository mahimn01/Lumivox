#if LOCAL_BUILD
    import Foundation

    /// Storage namespace for the personal "VoiceInk Local" build (Application Support folder and Keychain service).
    ///
    /// This is a fixed literal rather than `Bundle.main.bundleIdentifier` on purpose: if a build setting ever went
    /// wrong and this build ran with the official bundle id, a derived value would point straight at the official
    /// app's data folder and Keychain items. A literal can never collide with them.
    enum LocalBuildIdentity {
        static let namespace = "com.mahimn.VoiceInkLocal"
    }
#endif
