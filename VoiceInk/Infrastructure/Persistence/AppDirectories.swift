import Foundation

enum AppDirectories {
    private static let applicationSupport =
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support", isDirectory: true)

    #if LOCAL_BUILD
        // VoiceInk Local keeps its models and data in its own folder and never opens the official app's.
        static let downloads = applicationSupport.appendingPathComponent(
            LocalBuildIdentity.namespace, isDirectory: true)
    #else
        // Model downloads, shared by every build.
        static let downloads = applicationSupport.appendingPathComponent(
            "com.prakashjoshipax.VoiceInk", isDirectory: true)
    #endif

    // Separate in Debug so dev schema changes never reach release data.
    static let data: URL = {
        #if LOCAL_BUILD
            return downloads
        #elseif DEBUG
            return applicationSupport.appendingPathComponent("com.prakashjoshipax.VoiceInk.dev", isDirectory: true)
        #else
            return downloads
        #endif
    }()

    static let recordings = data.appendingPathComponent("Recordings", isDirectory: true)
}
