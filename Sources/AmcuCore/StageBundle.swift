import AppKit
import CryptoKit
import ImageIO
import MachO
import Security

public enum StageBundle {
    public static var appURL: URL { Stage.cacheDirectory.appendingPathComponent("stage-host/amcu.app", isDirectory: true) }
    /// Standalone user-facing app bundle in `~/Applications` so macOS Spotlight,
    /// Finder and Chrome's native host can launch the stage with its own stable
    /// signature and TCC grants.
    public static var installedAppURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/amcu Stage.app", isDirectory: true)
    }
    /// Once `~/Applications/amcu Stage.app` exists for the primary stage, every
    /// start and in-place upgrade uses it rather than keeping a second bundle
    /// with the same `CFBundleIdentifier` in `~/Library/Caches` (which splits
    /// LaunchServices registration, Dock pinning and TCC code requirements).
    public static var preferredAppURL: URL {
        if Stage.isDefaultInstance && FileManager.default.fileExists(atPath: installedAppURL.path) {
            return installedAppURL
        }
        return appURL
    }
    static var executableURL: URL { appURL.appendingPathComponent("Contents/MacOS/amcu") }
    public static var installedExecutableURL: URL { installedAppURL.appendingPathComponent("Contents/MacOS/amcu") }
    static var preferredExecutableURL: URL { preferredAppURL.appendingPathComponent("Contents/MacOS/amcu") }
    private static var legacyExecutableURL: URL { Stage.cacheDirectory.appendingPathComponent("stage-host/amcu") }
    private static let lsregister = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
    private static let iconRevision = "2"

    public static var identifier: String {
        Stage.identity.serial == 1 ? "cc.uoox.amcu.stage" : "cc.uoox.amcu.stage.\(Stage.identity.serial)"
    }

    public static var displayName: String {
        Stage.identity.serial == 1 ? "amcu Stage" : "amcu Stage \(Stage.identity.serial)"
    }

    public static var isCurrentProcessInside: Bool {
        let current = Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL.path
        if current == appURL.resolvingSymlinksInPath().standardizedFileURL.path { return true }
        if Stage.isDefaultInstance && current == installedAppURL.resolvingSymlinksInPath().standardizedFileURL.path { return true }
        return false
    }

    static func infoPlist(version: String) -> [String: Any] {
        [
            "CFBundleIdentifier": identifier,
            "CFBundleName": displayName,
            "CFBundleDisplayName": displayName,
            "CFBundleExecutable": "amcu",
            "CFBundleIconFile": "AppIcon",
            "CFBundlePackageType": "APPL",
            "CFBundleSignature": "????",
            "CFBundleShortVersionString": version,
            "CFBundleVersion": version,
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleDevelopmentRegion": "en",
            "CFBundleLocalizations": ["en", "zh-Hans"],
            "CFBundleAllowMixedLocalizations": true,
            "LSMinimumSystemVersion": "14.0",
            "LSApplicationCategoryType": "public.app-category.developer-tools",
            "NSHighResolutionCapable": true,
            "NSSupportsAutomaticGraphicsSwitching": true,
            "NSPrincipalClass": "NSApplication",
            "AmcuIconRevision": iconRevision
        ]
    }

    /// SHA-1 fingerprint (40 uppercase hex chars) of the leaf code-signing
    /// certificate on `binary`, or nil when `binary` is ad-hoc signed.
    public static func signingCertificateSHA1(of binary: URL) -> String? {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(binary as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode else { return nil }
        var infoRef: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoRef) == errSecSuccess,
              let info = infoRef as? [String: Any],
              let certs = info[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = certs.first else { return nil }
        let data = SecCertificateCopyData(leaf) as Data
        return Insecure.SHA1.hash(data: data).map { String(format: "%02X", $0) }.joined()
    }

    /// Resolves how to sign the stage `.app` bundle so its code requirement has
    /// `identifier "cc.uoox.amcu.stage"` AND the same certificate as `source`
    /// even when `AMCU_SIGN_IDENTITY` is absent from the runtime environment.
    public static func resolveSigner(
        identityListing: String,
        explicitIdentity: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        sourceCertificateSHA1: String? = nil
    ) -> SafariInstall.Signer {
        let entries = identityListing.split(separator: "\n").compactMap { line -> (hash: String, name: String)? in
            guard let open = line.firstIndex(of: "\""), let close = line.lastIndex(of: "\""), open < close else { return nil }
            let name = String(line[line.index(after: open)..<close])
            let prefix = line[..<open].split(whereSeparator: \.isWhitespace)
            return (prefix.last.map(String.init) ?? "", name)
        }
        func match(_ candidate: String?) -> SafariInstall.Signer? {
            guard let candidate, !candidate.isEmpty else { return nil }
            if let byHash = entries.first(where: { $0.hash.caseInsensitiveCompare(candidate) == .orderedSame }) {
                return .identity(byHash.hash)
            }
            if let exact = entries.first(where: { $0.name == candidate }) {
                return .identity(exact.name)
            }
            if let partial = entries.first(where: { $0.name.contains(candidate) }) {
                return .identity(partial.name)
            }
            return nil
        }
        if let found = match(explicitIdentity) { return found }
        if let found = match(environment["AMCU_SIGN_IDENTITY"]) { return found }
        if let found = match(sourceCertificateSHA1) { return found }
        return SafariInstall.chooseSigner(identityListing: identityListing, requested: nil)
    }

    /// Reads the `LC_UUID` build identifier from a Mach-O executable (thin or
    /// universal). Unlike raw file bytes, `LC_UUID` stays identical when the
    /// bundle copy is re-signed with `cc.uoox.amcu.stage`, while changing on
    /// every rebuild even when `AmcuVersion.string` has not been bumped.
    public static func machOUUID(of binary: URL) -> UUID? {
        guard let handle = try? FileHandle(forReadingFrom: binary) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 32768), head.count >= MemoryLayout<mach_header_64>.size else { return nil }

        func parseSlice(at sliceOffset: Int) -> UUID? {
            guard sliceOffset >= 0, sliceOffset + MemoryLayout<mach_header_64>.size <= head.count else { return nil }
            let magic = head.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: sliceOffset, as: UInt32.self) }
            guard magic == MH_MAGIC_64 else { return nil }
            let header = head.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: sliceOffset, as: mach_header_64.self) }
            var cursor = sliceOffset + MemoryLayout<mach_header_64>.size
            for _ in 0..<header.ncmds {
                guard cursor + MemoryLayout<load_command>.size <= head.count else { return nil }
                let lc = head.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: cursor, as: load_command.self) }
                guard lc.cmdsize >= MemoryLayout<load_command>.size, cursor + Int(lc.cmdsize) <= head.count else { return nil }
                if lc.cmd == UInt32(LC_UUID), Int(lc.cmdsize) >= MemoryLayout<uuid_command>.size {
                    let cmd = head.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: cursor, as: uuid_command.self) }
                    return UUID(uuid: cmd.uuid)
                }
                cursor += Int(lc.cmdsize)
            }
            return nil
        }

        let topMagic = head.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self) }
        if topMagic == MH_MAGIC_64 {
            return parseSlice(at: 0)
        }
        if topMagic == FAT_MAGIC || topMagic == FAT_CIGAM {
            let swap = topMagic == FAT_CIGAM
            let nfatRaw = head.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) }
            let nfat = swap ? nfatRaw.byteSwapped : nfatRaw
            let archOffset = MemoryLayout<fat_header>.size
            guard nfat > 0, archOffset + MemoryLayout<fat_arch>.size <= head.count else { return nil }
            let rawSliceOffset = head.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: archOffset + 8, as: UInt32.self) }
            let firstOffset = Int(swap ? rawSliceOffset.byteSwapped : rawSliceOffset)
            if firstOffset + 16384 <= head.count, let uuid = parseSlice(at: firstOffset) {
                return uuid
            }
            try? handle.seek(toOffset: UInt64(firstOffset))
            guard let sliceData = try? handle.read(upToCount: 32768), sliceData.count >= MemoryLayout<mach_header_64>.size else { return nil }
            let header = sliceData.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: mach_header_64.self) }
            guard header.magic == MH_MAGIC_64 else { return nil }
            var cursor = MemoryLayout<mach_header_64>.size
            for _ in 0..<header.ncmds {
                guard cursor + MemoryLayout<load_command>.size <= sliceData.count else { return nil }
                let lc = sliceData.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: cursor, as: load_command.self) }
                guard lc.cmdsize >= MemoryLayout<load_command>.size, cursor + Int(lc.cmdsize) <= sliceData.count else { return nil }
                if lc.cmd == UInt32(LC_UUID), Int(lc.cmdsize) >= MemoryLayout<uuid_command>.size {
                    let cmd = sliceData.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: cursor, as: uuid_command.self) }
                    return UUID(uuid: cmd.uuid)
                }
                cursor += Int(lc.cmdsize)
            }
        }
        return nil
    }

    public static func sameBuild(_ a: URL, _ b: URL) -> Bool {
        if a.resolvingSymlinksInPath().path == b.resolvingSymlinksInPath().path { return true }
        if let ua = machOUUID(of: a), let ub = machOUUID(of: b) { return ua == ub }
        return FileManager.default.contentsEqual(atPath: a.path, andPath: b.path)
    }

    private static func bundleIsCurrentAndSigned(_ bundleURL: URL, matchingSource source: URL, expectedIdentifier: String, expectedCertSHA1: String?) -> Bool {
        let manager = FileManager.default
        let executable = bundleURL.appendingPathComponent("Contents/MacOS/amcu")
        let infoURL = bundleURL.appendingPathComponent("Contents/Info.plist")
        let iconURL = bundleURL.appendingPathComponent("Contents/Resources/AppIcon.icns")
        guard manager.fileExists(atPath: executable.path),
              manager.fileExists(atPath: iconURL.path),
              let data = try? Data(contentsOf: infoURL),
              let previous = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              previous["CFBundleVersion"] as? String == AmcuVersion.string,
              previous["CFBundleIdentifier"] as? String == expectedIdentifier,
              previous["CFBundleDisplayName"] as? String == displayName,
              previous["AmcuIconRevision"] as? String == iconRevision else { return false }
        if !sameBuild(source, executable) {
            return false
        }
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundleURL as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode else { return false }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString("identifier \"\(expectedIdentifier)\"" as CFString, [], &requirement) == errSecSuccess,
              SecStaticCodeCheckValidity(staticCode, [], requirement) == errSecSuccess else { return false }
        var infoRef: CFDictionary?
        guard manager.fileExists(atPath: bundleURL.appendingPathComponent("Contents/_CodeSignature/CodeResources").path),
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoRef) == errSecSuccess,
              let info = infoRef as? [String: Any],
              info[kSecCodeInfoIdentifier as String] as? String == expectedIdentifier else { return false }
        if let expectedCertSHA1 {
            let certs = info[kSecCodeInfoCertificates as String] as? [SecCertificate]
            let actualSHA1 = certs?.first.map { cert in
                Insecure.SHA1.hash(data: SecCertificateCopyData(cert) as Data).map { String(format: "%02X", $0) }.joined()
            }
            if actualSHA1?.caseInsensitiveCompare(expectedCertSHA1) != .orderedSame { return false }
        }
        return true
    }

    @discardableResult
    static func install(from source: URL, to bundleURL: URL? = nil, signIdentity: String? = nil, forceSign: Bool = false) throws -> (executablePath: String, signedWith: String) {
        let manager = FileManager.default
        let targetBundle = bundleURL ?? preferredAppURL
        let resolvedSource = source.resolvingSymlinksInPath()
        let sourceCertSHA1 = signingCertificateSHA1(of: resolvedSource)
        let targetExecutable = targetBundle.appendingPathComponent("Contents/MacOS/amcu")

        if !forceSign, signIdentity == nil,
           bundleIsCurrentAndSigned(targetBundle, matchingSource: resolvedSource, expectedIdentifier: identifier, expectedCertSHA1: sourceCertSHA1) {
            retireDuplicateCacheBundleIfNeeded(installedTarget: targetBundle)
            return (targetExecutable.path, sourceCertSHA1 ?? "cached")
        }

        let parent = targetBundle.deletingLastPathComponent()
        let isUserApplications = targetBundle.standardizedFileURL == installedAppURL.standardizedFileURL
        let dirPerms: Int = isUserApplications ? 0o755 : 0o700
        do {
            try manager.createDirectory(at: parent, withIntermediateDirectories: true, attributes: isUserApplications ? nil : [.posixPermissions: 0o700])
        } catch {
            throw AmcuError(.stageUnavailable, "could not make parent directory for \(targetBundle.path): \(error.localizedDescription)")
        }

        // Assemble and codesign a fresh staging `.app` before swapping it into
        // place so a running host never sees its mapped Mach-O vnode rewritten
        // in place (which triggers SIGKILL / CS_INVALID on Apple Silicon), and
        // the bundle's code signature always carries `cc.uoox.amcu.stage` bound
        // to `Contents/Info.plist` rather than the bare CLI's `cc.uoox.amcu`.
        let staging = parent.appendingPathComponent(".amcu-stage-\(getpid())-\(UInt32.random(in: 1000...9999)).app", isDirectory: true)
        try? manager.removeItem(at: staging)
        defer { try? manager.removeItem(at: staging) }

        let contentsURL = staging.appendingPathComponent("Contents", isDirectory: true)
        let resources = contentsURL.appendingPathComponent("Resources", isDirectory: true)
        let stagingExecutable = contentsURL.appendingPathComponent("MacOS/amcu")
        do {
            try manager.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: dirPerms])
            try manager.createDirectory(at: resources, withIntermediateDirectories: true, attributes: [.posixPermissions: dirPerms])
            try manager.createDirectory(at: stagingExecutable.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: dirPerms])
            let plistData = try PropertyListSerialization.data(fromPropertyList: infoPlist(version: AmcuVersion.string), format: .xml, options: 0)
            try plistData.write(to: contentsURL.appendingPathComponent("Info.plist"), options: .atomic)
            try Data("APPL????".utf8).write(to: contentsURL.appendingPathComponent("PkgInfo"), options: .atomic)
            if let icns = StageIcon.icns() {
                try icns.write(to: resources.appendingPathComponent("AppIcon.icns"), options: .atomic)
            }
            try manager.copyItem(at: resolvedSource, to: stagingExecutable)
        } catch {
            throw AmcuError(.stageUnavailable, "could not assemble the stage app at \(targetBundle.path): \(error.localizedDescription)")
        }

        let listing = (try? SafariInstall.run("/usr/bin/security", ["find-identity", "-v", "-p", "codesigning"]).output) ?? ""
        let signer = resolveSigner(identityListing: listing, explicitIdentity: signIdentity, sourceCertificateSHA1: sourceCertSHA1)
        let signResult = try SafariInstall.run("/usr/bin/codesign", [
            "--force", "--deep", "--identifier", identifier, "--sign", signer.codesignArgument, staging.path
        ])
        guard signResult.status == 0 else {
            throw AmcuError(.stageUnavailable, "codesign failed for \(targetBundle.path): \(signResult.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }

        let backup = parent.appendingPathComponent(".amcu-stage-old-\(getpid()).app", isDirectory: true)
        try? manager.removeItem(at: backup)
        let hadExisting = manager.fileExists(atPath: targetBundle.path)
        if hadExisting {
            do {
                try manager.moveItem(at: targetBundle, to: backup)
            } catch {
                throw AmcuError(.stageUnavailable, "could not replace \(targetBundle.path): \(error.localizedDescription)")
            }
        }
        do {
            try manager.moveItem(at: staging, to: targetBundle)
        } catch {
            if hadExisting { try? manager.moveItem(at: backup, to: targetBundle) }
            throw AmcuError(.stageUnavailable, "could not put \(targetBundle.path) in place: \(error.localizedDescription)")
        }
        try? manager.removeItem(at: backup)

        if manager.fileExists(atPath: legacyExecutableURL.path) {
            try? manager.removeItem(at: legacyExecutableURL)
        }
        retireDuplicateCacheBundleIfNeeded(installedTarget: targetBundle)
        if isUserApplications {
            _ = try? SafariInstall.run(lsregister, ["-f", targetBundle.path])
        }
        return (targetExecutable.path, signer.description)
    }

    @discardableResult
    static func install(from source: URL) throws -> String {
        try install(from: source, to: nil, signIdentity: nil, forceSign: false).executablePath
    }

    private static func retireDuplicateCacheBundleIfNeeded(installedTarget: URL) {
        guard Stage.isDefaultInstance,
              installedTarget.standardizedFileURL == installedAppURL.standardizedFileURL,
              FileManager.default.fileExists(atPath: appURL.path) else { return }
        _ = try? SafariInstall.run(lsregister, ["-u", appURL.path])
        let current = Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL.path
        if current != appURL.resolvingSymlinksInPath().standardizedFileURL.path {
            try? FileManager.default.removeItem(at: appURL)
        }
    }

    /// Installs and signs `~/Applications/amcu Stage.app`, then registers it
    /// with Launch Services so Finder, Spotlight and browser extensions can
    /// start the stage with its own TCC grants.
    public static func installStandaloneApp(signIdentity: String? = nil) throws -> (appPath: String, signedWith: String) {
        let running = URL(fileURLWithPath: Responsibility.executablePath).resolvingSymlinksInPath()
        let source = (StageBundle.isCurrentProcessInside ? Stage.defaultCLIBinaryURL : nil) ?? running
        let result = try install(from: source, to: installedAppURL, signIdentity: signIdentity, forceSign: true)
        return (installedAppURL.path, result.signedWith)
    }
}

enum StageIcon {
    static func image(side: CGFloat = 512) -> NSImage {
        NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            draw(in: rect)
            return true
        }
    }

    static func draw(in rect: NSRect) {
        let side = rect.width
        let body = rect.insetBy(dx: side * 0.098, dy: side * 0.098)
        let radius = body.width * 0.225
        let path = NSBezierPath(roundedRect: body, xRadius: radius, yRadius: radius)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
        shadow.shadowBlurRadius = side * 0.022
        shadow.shadowOffset = NSSize(width: 0, height: -side * 0.009)
        shadow.set()
        NSColor(srgbRed: 0.93, green: 0.36, blue: 0.20, alpha: 1).setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        NSGradient(colors: [
            NSColor(srgbRed: 1.00, green: 0.66, blue: 0.30, alpha: 1),
            NSColor(srgbRed: 0.95, green: 0.42, blue: 0.22, alpha: 1),
            NSColor(srgbRed: 0.80, green: 0.22, blue: 0.24, alpha: 1)
        ])?.draw(in: body, angle: -90)
        let floor = NSRect(x: body.minX, y: body.minY, width: body.width, height: body.height * 0.2)
        NSColor.black.withAlphaComponent(0.10).setFill()
        floor.fill()
        NSGraphicsContext.restoreGraphicsState()
        let configuration = NSImage.SymbolConfiguration(pointSize: body.width * 0.42, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
        if let symbol = NSImage(systemSymbolName: "theatermasks.fill", accessibilityDescription: nil)?.withSymbolConfiguration(configuration) {
            let size = symbol.size
            let origin = NSPoint(x: body.midX - size.width / 2, y: body.midY - size.height / 2 + body.height * 0.035)
            NSGraphicsContext.saveGraphicsState()
            let glyphShadow = NSShadow()
            glyphShadow.shadowColor = NSColor.black.withAlphaComponent(0.22)
            glyphShadow.shadowBlurRadius = side * 0.012
            glyphShadow.shadowOffset = NSSize(width: 0, height: -side * 0.006)
            glyphShadow.set()
            symbol.draw(in: NSRect(origin: origin, size: size))
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    static func cgImage(pixels: Int) -> CGImage? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = NSSize(width: pixels, height: pixels)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
        context.flushGraphics()
        return rep.cgImage
    }

    static func icns() -> Data? {
        let data = NSMutableData()
        let sizes = [16, 32, 64, 128, 256, 512, 1024]
        guard let destination = CGImageDestinationCreateWithData(data, "com.apple.icns" as CFString, sizes.count, nil) else { return nil }
        for pixels in sizes {
            guard let image = cgImage(pixels: pixels) else { return nil }
            CGImageDestinationAddImage(destination, image, nil)
        }
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
