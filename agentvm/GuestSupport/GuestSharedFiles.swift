import Foundation

/// Paths inside the guest's automatic VirtioFS mount, including before login.
enum GuestSharedFiles {
    static let volume = URL(filePath: "/Volumes/My Shared Files", directoryHint: .isDirectory)
    static let setupName = "AgentVM Setup"
    static let setup = volume.appending(path: setupName, directoryHint: .isDirectory)
    static let setupApp = setup.appending(path: "AgentVM-Guest.app", directoryHint: .isDirectory)
    static let setupExecutable = setupApp.appending(path: "Contents/MacOS/AgentVM-Guest")
}
