import CloudKit
import Foundation

#if os(macOS)
import Security
#endif

/// Whether iCloud can be used at all: by this build, and by this device.
public enum ICloudAccess {

    /// The CloudKit container, as the entitlements files and the developer portal name it.
    public static let containerIdentifier = "iCloud.com.kittmedia.ReadRead"

    /// Whether this build may talk to CloudKit.
    ///
    /// Asked before any `CKContainer` is made, because making one without the entitlement ends the
    /// process instead of throwing. On the Mac that is an ordinary case: macOS refuses to launch an
    /// app that has the entitlement without a provisioning profile, so ad-hoc builds leave it out.
    /// iOS builds always have it, and iOS has no API to ask.
    public static let isSupported: Bool = {
        #if os(macOS)
        guard
            let task = SecTaskCreateFromSelf(nil),
            let containers = SecTaskCopyValueForEntitlement(
                task,
                "com.apple.developer.icloud-container-identifiers" as CFString,
                nil
            ) as? [String]
        else { return false }
        return containers.contains(containerIdentifier)
        #else
        return true
        #endif
    }()

    /// Whether this device can reach a private database right now.
    public enum AccountStatus: Sendable, Equatable {
        case available
        case notSignedIn

        /// Blocked by parental controls or a device management profile.
        case restricted

        /// Signed in, but not usable at the moment, for instance until the password is entered
        /// again. Also covers a status that could not be read.
        case temporarilyUnavailable

        /// This build has no iCloud entitlement.
        case unsupported
    }

    public static func accountStatus() async -> AccountStatus {
        guard isSupported else { return .unsupported }
        switch try? await CKContainer(identifier: containerIdentifier).accountStatus() {
        case .available: return .available
        case .noAccount: return .notSignedIn
        case .restricted: return .restricted
        default: return .temporarilyUnavailable
        }
    }
}
