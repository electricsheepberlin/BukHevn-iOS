import Foundation
import Combine

enum DownloadStatus: String, Codable {
    case queued, paused, downloading, completed, failed
}

struct DownloadJob: Codable, Identifiable, Hashable {
    let id: UUID
    let bookID: String
    let title: String
    var status: DownloadStatus
    var progress: Double
    var errorMessage: String?
}

@MainActor
final class DownloadQueueStore: ObservableObject {
    @Published private(set) var jobs: [DownloadJob] = []
    @Published var errorMessage: String?
    private let key = "bookHaven.downloadJobs"

    init() {
        if let data = UserDefaults.standard.data(forKey: key), let saved = try? JSONDecoder().decode([DownloadJob].self, from: data) {
            jobs = saved
        }
    }

    func enqueue(_ book: Book) {
        guard book.hasDownloadSource else {
            errorMessage = "This record has no torrent hash or download URL. Import a manifest with a source field first."
            return
        }
        guard !jobs.contains(where: { $0.bookID == book.id && $0.status != .completed }) else { return }
        jobs.insert(DownloadJob(id: UUID(), bookID: book.id, title: book.title, status: .queued, progress: 0, errorMessage: nil), at: 0)
        persist()
    }

    func pause(_ job: DownloadJob) { update(job, status: .paused) }
    func resume(_ job: DownloadJob) { update(job, status: .queued) }
    func remove(_ job: DownloadJob) { jobs.removeAll { $0.id == job.id }; persist() }

    private func update(_ job: DownloadJob, status: DownloadStatus) {
        guard let index = jobs.firstIndex(where: { $0.id == job.id }) else { return }
        jobs[index].status = status
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(jobs) { UserDefaults.standard.set(data, forKey: key) }
    }
}
