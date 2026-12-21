import Foundation
import OpenDirectory
import Security

/// The Windows password when it is the user's Mac password: checked against
/// the Mac account, and kept in the login Keychain rather than in a file.
public enum Secrets {
    /// Whether `password` is the password of the Mac user running macWinBoat.
    public static func isMacPassword(_ password: String) -> Bool {
        guard let node = try? ODNode(session: .default(), type: ODNodeType(kODNodeTypeLocalNodes)),
              let record = try? node.record(withRecordType: kODRecordTypeUsers, name: NSUserName(), attributes: nil)
        else { return false }
        return (try? record.verifyPassword(password)) != nil
    }

    private static let service = "macWinBoat Windows password"

    public static func save(_ password: String, for account: String) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service, kSecAttrAccount as String: account]
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = Data(password.utf8)
        item[kSecAttrLabel as String] = "macWinBoat (Windows sign-in)"
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw VM.VMError.failed("couldn't save the Windows password in the Keychain (\(status))")
        }
    }

    public static func load(for account: String) throws -> String {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service, kSecAttrAccount as String: account,
                                    kSecReturnData as String: true]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            throw VM.VMError.failed("couldn't read the Windows password from the Keychain (\(status))")
        }
        return String(decoding: data, as: UTF8.self)
    }
}
