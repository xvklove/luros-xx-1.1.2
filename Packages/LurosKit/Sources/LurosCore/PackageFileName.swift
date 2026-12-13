import Foundation

/// Names shared by the native packager, workspace builds and distribution UI.
/// Repository and release assets retain the Debian-compatible legacy spelling.
public enum PackageFileName {
    private static let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.+-~_%")

    public static func escaped(_ version: String) -> String {
        version.replacingOccurrences(of: ":", with: "%3a")
    }

    public static func distributionArchitecture(flavor: String) -> String? {
        switch flavor {
        case "rootless": return "arm64"
        case "roothide": return "arm64e"
        default: return nil
        }
    }

    /// `<Package>-<Version>-<flavor>-<arch>.deb`; nil rather than an unsafe path.
    public static func distribution(package: String, version: String, flavor: String) -> String? {
        guard let architecture = distributionArchitecture(flavor: flavor) else { return nil }
        return checked("\(package)-\(escaped(version))-\(flavor)-\(architecture).deb", package: package, version: version)
    }

    public static func legacy(package: String, version: String, architecture: String) -> String? {
        guard !architecture.isEmpty else { return nil }
        return checked("\(package)_\(escaped(version))_\(architecture).deb", package: package, version: version)
    }

    private static func checked(_ name: String, package: String, version: String) -> String? {
        guard !package.isEmpty, !version.isEmpty,
              !name.hasPrefix("."), name.count <= 255,
              name.dropLast(4).allSatisfy(allowed.contains)
        else { return nil }
        return name
    }
}
