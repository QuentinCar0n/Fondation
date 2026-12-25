import Foundation

extension FondationStoreViewModel {
    /// The files of the chat's diff the person marked as viewed.
    public func refreshViewedFiles(threadId: String) async {
        guard let (data, _) = try? await session.data(from: baseURL.appendingPathComponent("api/threads/\(threadId)/viewed")),
              let list = try? JSONDecoder().decode([String].self, from: data) else { return }
        viewedFiles = Set(list)
    }
}
