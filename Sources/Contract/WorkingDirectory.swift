import Foundation

/// The working directory new work is anchored to — the process cwd ("from
/// where you stand"), falling back to the user's home directory when
/// the cwd is unusable: empty, `/` (a Finder-launched GUI's cwd), or a path
/// that no longer exists.
///
/// Lives in Contract (not Presentation) so both `Presentation` (the spy's
/// `.project` scope, a brand-new session's composer default) and `Circuit`
/// (resume's cwd-mismatch verdict, comparing a session's stored cwd against
/// this) agree on the same "effective cwd" — Circuit cannot import
/// Presentation, so a single shared definition here is the one place that
/// keeps every cwd-shaped entry point honest, per the ring rule
/// ("Presentation must never import Circuit… Circuit must never import
/// Presentation").
package func usableWorkingDirectory() -> String {
    let cwd = FileManager.default.currentDirectoryPath
    let isUsable = !cwd.isEmpty && cwd != "/" && FileManager.default.fileExists(atPath: cwd)
    return isUsable ? cwd : FileManager.default.homeDirectoryForCurrentUser.path
}

/// The directory a *new* session starts in: the prompt tab's
/// `savedDirectories.first` when it is set and still an existing directory,
/// else the dynamic `usableWorkingDirectory()` resolution above — a stale
/// setting (the directory was deleted/renamed since) degrades to the
/// pre-settings behavior instead of failing the send. Shared by Presentation
/// (the start composer's cwd-chip default, via `GazzoApp`'s provider) and the
/// payload build (`SessionsViewModel.startSession`'s `.stay` baseline) so the
/// chip can never claim a directory the session won't actually run in.
package func defaultWorkingDirectory(_ settings: GazzoSettings) -> String {
    var isDirectory: ObjCBool = false
    guard let path = settings.savedDirectories.first,
          FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
          isDirectory.boolValue
    else { return usableWorkingDirectory() }
    return path
}
