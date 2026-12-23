import Foundation

// MARK: - Installation ID Management
extension KeychainService {
    func getOrCreateInstallationId() -> String {
        do {
            let existingId = try loadString(for: .installationId)
            return existingId
        } catch {
            Log.warning("Failed to load installation ID, will create new one", category: .auth)
        }

        let newId = UUID().uuidString
        do {
            try saveString(newId, for: .installationId, withAccess: .afterFirstUnlockThisDeviceOnly)
        } catch {
            Log.error("Failed to save installation ID", category: .auth, error: error)
        }

        // Also create installation timestamp when creating new installation ID
        setInstallationTimestamp()

        return newId
    }

    func setInstallationTimestamp(_ date: Date = Date()) {
        let timestamp = date.timeIntervalSince1970
        do {
            try saveString(String(timestamp), for: .installationTimestamp, withAccess: .afterFirstUnlockThisDeviceOnly)
        } catch {
            Log.error("Failed to save installation timestamp", category: .auth, error: error)
        }
    }
}
