extension CrashReporter {
    /// The address of the app's project in Rustrak, which has one per app and platform. Without it,
    /// nothing is reported. It's not a secret, as it only allows sending reports.
    #if os(macOS)
    static let projectDSN = "https://51bf063224f6441980120018c738d825@rustrak.kittmedia.com/8"
    #elseif os(iOS)
    static let projectDSN = "https://a6b02f2245b549a3a9cc538f11adc2a7@rustrak.kittmedia.com/9"
    #endif
}
