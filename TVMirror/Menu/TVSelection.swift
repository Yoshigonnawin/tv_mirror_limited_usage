enum TVSelection {
    static func automaticIP(selectedIP: String?, foundIPs: [String]) -> String? {
        guard selectedIP == nil, foundIPs.count == 1 else { return nil }
        return foundIPs.first
    }
}
