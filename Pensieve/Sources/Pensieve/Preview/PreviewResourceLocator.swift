import Foundation

/// Locates preview resources without touching SwiftPM's generated
/// `Bundle.module` accessor. That accessor traps when a manually bundled
/// release app does not mirror SwiftPM's expected bundle layout exactly.
enum PreviewResourceLocator {
  static let resourceBundleName = "Pensieve_Pensieve.bundle"

  static func css(named name: String, candidateDirectories: [URL] = defaultCandidateDirectories())
    -> String?
  {
    resource(named: name, extension: "css", candidateDirectories: candidateDirectories)
  }

  static func javascript(
    named name: String,
    candidateDirectories: [URL] = defaultCandidateDirectories()
  ) -> String? {
    resource(named: name, extension: "js", candidateDirectories: candidateDirectories)
  }

  static func fallbackBaseURL(candidateDirectories: [URL] = defaultCandidateDirectories()) -> URL? {
    candidateDirectories.first { directory in
      var isDirectory: ObjCBool = false
      return FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory)
        && isDirectory.boolValue
    }
  }

  static func defaultCandidateDirectories() -> [URL] {
    candidateDirectories(
      appBundleURL: Bundle.main.bundleURL,
      appResourceURL: Bundle.main.resourceURL,
      includeSourceFallback: true)
  }

  /// SwiftPM's resource bundle on macOS is a real bundle: its files live in
  /// `Pensieve_Pensieve.bundle/Contents/Resources`, both in `.build/<config>/`
  /// and inside the shipped `Pensieve.app/Contents/Resources/`. Probing only the
  /// bundle root missed every file in a release app; it went unnoticed because the
  /// source-tree fallback below answered instead — until release builds moved to
  /// a temporary snapshot (54665ea), whose `#filePath` no longer exists after the
  /// build. Mermaid, both Flavor stylesheets, KaTeX and the skin fonts all then
  /// resolved to nothing in the installed app.
  ///
  /// The source-tree fallback is a developer convenience only (a bare `swift run`
  /// executable has no bundle next to it); release builds compile it out, path and all.
  static func candidateDirectories(
    appBundleURL: URL,
    appResourceURL: URL?,
    includeSourceFallback: Bool
  ) -> [URL] {
    var directories = [appBundleURL.appendingPathComponent(resourceBundleName)]
    if let resourceURL = appResourceURL {
      directories.append(resourceURL.appendingPathComponent(resourceBundleName))
    }
    directories = directories.flatMap { bundle in
      [bundle.appendingPathComponent("Contents/Resources", isDirectory: true), bundle]
    }

    if let resourceURL = appResourceURL {
      directories.append(resourceURL)
    }

    if includeSourceFallback, let sourceResources = sourceResourcesURL() {
      directories.append(sourceResources)
    }
    return uniqueDirectories(directories)
  }

  private static func sourceResourcesURL() -> URL? {
    #if DEBUG
      URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Resources")
    #else
      nil
    #endif
  }

  private static func readUTF8File(at url: URL) -> String? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return String(data: data, encoding: .utf8)
  }

  private static func resource(
    named name: String,
    extension fileExtension: String,
    candidateDirectories: [URL]
  ) -> String? {
    let fileName = "\(name).\(fileExtension)"
    for directory in candidateDirectories {
      let url = directory.appendingPathComponent(fileName)
      if let contents = readUTF8File(at: url) {
        return contents
      }
    }
    return nil
  }

  private static func uniqueDirectories(_ directories: [URL]) -> [URL] {
    var seen = Set<String>()
    return directories.filter { directory in
      seen.insert(directory.standardizedFileURL.path).inserted
    }
  }
}
