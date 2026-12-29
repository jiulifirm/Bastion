import Darwin
import Foundation
import Security

public enum NativeCodeIdentity {
    private static let flags = SecCSFlags(rawValue: 0)

    private static func process(_ pid: pid_t) -> SecCode? {
        guard pid > 0 else { return nil }
        var code: SecCode?
        let attributes = [kSecGuestAttributePid as String: pid] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, flags, &code) == errSecSuccess else { return nil }
        return code
    }

    public static func matchesCurrentExecutable(_ pid: pid_t) -> Bool {
        var own: SecCode?, disk: SecStaticCode?, requirement: SecRequirement?
        guard SecCodeCopySelf(flags, &own) == errSecSuccess, let own,
              SecCodeCopyStaticCode(own, flags, &disk) == errSecSuccess, let disk,
              SecCodeCopyDesignatedRequirement(disk, flags, &requirement) == errSecSuccess,
              let requirement, let peer = process(pid) else { return false }
        return SecCodeCheckValidity(peer, flags, requirement) == errSecSuccess
    }

    public static func isEgoParent() -> Bool {
        // Pin the vendor's Developer ID, not an executable name or an origin argument supplied by a caller.
        let expression = #"anchor apple generic and identifier "com.citrolabs.ego.lite" and certificate leaf[subject.OU] = "JGQLC6YQYJ""#
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(expression as CFString, flags, &requirement) == errSecSuccess,
              let requirement, let parent = process(getppid()) else { return false }
        return SecCodeCheckValidity(parent, flags, requirement) == errSecSuccess
    }
}
