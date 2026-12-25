import Foundation
import Combine

enum DownloadStatus: String, Codable {
    case queued, paused, downloading, completed, failed
}

struct DownloadJob: Codable, Identifiable, Hashable {
    let id: UUID
    let bookID: String
    let title: String
    var selection: FileSelection?
    var output: URL? {
        guard let selection else { return nil }
        return URL.documentsDirectory.appendingPathComponent(id.uuidString).appendingPathComponent(selection.name)
    }
    let fileName: String?
    var status: DownloadStatus
    var progress: Double
    var errorMessage: String?
}

@MainActor
final class DownloadQueueStore: ObservableObject {
    @Published private(set) var jobs: [DownloadJob] = []
    @Published private(set) var swarm: [UUID: String] = [:]
    @Published var errorMessage: String?
    private let key = "bookHaven.downloadJobs"
    private let engine = TorrentTransferEngine()
    private var activeTasks: [UUID: Task<Void, Never>] = [:]

    init() {
        if let data = UserDefaults.standard.data(forKey: key), let saved = try? JSONDecoder().decode([DownloadJob].self, from: data) {
            jobs = saved.map { old in
                var job = old
                if job.status == .downloading || job.status == .queued { job.status = .paused }
                return job
            }
        }
    }

    func enqueue(_ item: FileSelection) {
        guard !jobs.contains(where: { $0.bookID == item.id }) else { return }
        let job = DownloadJob(id: UUID(), bookID: item.id, title: item.displayTitle, selection: item,
                              fileName: item.name, status: .queued, progress: 0, errorMessage: nil)
        jobs.insert(job, at: 0)
        persist()
        start(job)
    }

    func pause(_ job: DownloadJob) {
        activeTasks[job.id]?.cancel()
        activeTasks[job.id] = nil
        swarm[job.id] = nil
        update(job, status: .paused)
    }

    func resume(_ job: DownloadJob) {
        update(job, status: .queued)
        if let current = jobs.first(where: { $0.id == job.id }) { start(current) }
    }

    func remove(_ job: DownloadJob) {
        activeTasks[job.id]?.cancel()
        activeTasks[job.id] = nil
        swarm[job.id] = nil
        jobs.removeAll { $0.id == job.id }
        persist()
    }

    private func update(_ job: DownloadJob, status: DownloadStatus) {
        guard let index = jobs.firstIndex(where: { $0.id == job.id }) else { return }
        jobs[index].status = status
        jobs[index].errorMessage = nil
        persist()
    }

    private func start(_ job: DownloadJob) {
        guard activeTasks[job.id] == nil else { return }
        guard let item = job.selection, let destination = job.output else {
            setFailure(job.id, message: "Remove this old job and choose a file in Files.")
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.run(job, item: item, destination: destination)
        }
        activeTasks[job.id] = task
    }

    private func run(_ job: DownloadJob, item: FileSelection, destination: URL) async {
        guard !Task.isCancelled else { return }
        swarm[job.id] = nil
        update(job, status: .downloading)
        do {
            try await engine.download(item: item, destination: destination, status: { [weak self] message in
                if !Task.isCancelled { self?.swarm[job.id] = message }
            }) { [weak self] progress in
                Task { @MainActor [weak self] in self?.setProgress(job.id, progress: progress) }
            }
            guard !Task.isCancelled else { return }
            update(job, status: .completed)
        } catch {
            guard !Task.isCancelled else { return }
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
