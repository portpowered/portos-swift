/// This SDK's version and User-Agent.
public enum PortOSVersion {
    /// This SDK's version (the release workflow checks the git tag equals it).
    public static let sdk = "0.1.0"
    /// `portos-swift/<sdk> contract/<contract version>`, sent as User-Agent and X-Portos-Client.
    public static let userAgent = "portos-swift/\(sdk) contract/\(PortOSContract.version)"
}
