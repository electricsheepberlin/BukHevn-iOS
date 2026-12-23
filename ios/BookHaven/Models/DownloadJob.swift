import Foundation
import Combine

enum DownloadStatus: String, Codable {
    case queued, paused, downloading, completed, failed
}

struct DownloadJob: Codable, Identifiable, Hashable {
    let id: UUID
    let bookID: String
    let title: String
    let torrentURL: URL?
    let fileName: String?
    var status: DownloadStatus
    var progress: Double
    var errorMessage: String?
}

@MainActor
final class DownloadQueueStore: ObservableObject {
    @Published private(set) var jobs: [DownloadJob] = []
    @Published var errorMessage: String?
    private let key = "bookHaven.downloadJobs"
    private let engine = TorrentTransferEngine()
    private var activeTasks: [UUID: Task<Void, Never>] = [:]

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
        let job = DownloadJob(id: UUID(), bookID: book.id, title: book.title, torrentURL: book.torrentURL, fileName: book.fileName, status: .queued, progress: 0, errorMessage: nil)
        jobs.insert(job, at: 0)
        persist()
        start(job)
    }

    func pause(_ job: DownloadJob) {
        activeTasks[job.id]?.cancel()
        activeTasks[job.id] = nil
        update(job, status: .paused)
    }

    func resume(_ job: DownloadJob) {
        update(job, status: .queued)
        if let current = jobs.first(where: { $0.id == job.id }) { start(current) }
    }

    func remove(_ job: DownloadJob) {
        activeTasks[job.id]?.cancel()
        activeTasks[job.id] = nil
        jobs.removeAll { $0.id == job.id }
        persist()
    }

    private func update(_ job: DownloadJob, status: DownloadStatus) {
        guard let index = jobs.firstIndex(where: { $0.id == job.id }) else { return }
        jobs[index].status = status
        persist()
    }

    private func start(_ job: DownloadJob) {
        guard activeTasks[job.id] == nil else { return }
        guard let torrentURL = job.torrentURL else {
            setFailure(job.id, message: TorrentEngineError.missingTorrentURL.localizedDescription)
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.run(job, torrentURL: torrentURL)
        }
        activeTasks[job.id] = task
    }

    private func run(_ job: DownloadJob, torrentURL: URL) async {
        update(job, status: .downloading)
        let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let requestedName = job.fileName?.isEmpty == false ? job.fileName! : job.title
        let safeName = URL(fileURLWithPath: requestedName).lastPathComponent.replacingOccurrences(of: "..", with: "-")
        let destination = directory.appendingPathComponent(safeName)
        do {
            try await engine.download(torrentURL: torrentURL, destination: destination) { [weak self] progress in
                Task { @MainActor [weak self] in self?.setProgress(job.id, progress: progress) }
            }
            update(job, status: .completed)
        } catch is CancellationError {
            update(job, status: .paused)
        } catch {
            setFailure(job.id, message: error.localizedDescription)
        }
        activeTasks[job.id] = nil
        persist()
    }

    private func setProgress(_ id: UUID, progress: Double) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[index].progress = progress
        persist()
    }

    private func setFailure(_ id: UUID, message: String) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[index].status = .failed
        jobs[index].errorMessage = message
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(jobs) { UserDefaults.standard.set(data, forKey: key) }
    }
}
