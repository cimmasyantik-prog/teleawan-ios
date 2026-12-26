import Foundation
import Security
import Photos
import UniformTypeIdentifiers

// MARK: - Model

struct Part: Codable, Identifiable {
    var id = UUID()
    var index: Int
    var fileId: String
    var messageId: Int
    var size: Int64
}

struct StoredFile: Codable, Identifiable {
    var id = UUID()
    var name: String
    var size: Int64
    var folder: String
    var date: Date
    var parts: [Part]
    var assetID: String?      // PHAsset localIdentifier bila dari Foto
    var freed: Bool = false   // sudah dihapus dari iPhone
    var isImage: Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return ["jpg", "jpeg", "png", "heic", "heif", "gif", "webp"].contains(ext)
    }
    var isVideo: Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return ["mp4", "mov", "m4v", "avi", "mkv"].contains(ext)
    }
    var icon: String { isImage ? "photo.fill" : (isVideo ? "video.fill" : "doc.fill") }
}

struct UploadJob: Identifiable {
    var id = UUID()
    var name: String
    var size: Int64
    var folder: String
    var localURL: URL
    var assetID: String?
    var progress: Double = 0
    var status: String = "Mengantre"
    var gagal: Bool = false
    var selesai: Bool = false
}

func formatBytes(_ b: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
}

// MARK: - Keychain (token bot)

enum Keychain {
    static func simpan(_ nilai: String, kunci: String) {
        let data = Data(nilai.utf8)
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrAccount as String: kunci]
        SecItemDelete(q as CFDictionary)
        var baru = q
        baru[kSecValueData as String] = data
        baru[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(baru as CFDictionary, nil)
    }
    static func ambil(_ kunci: String) -> String {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrAccount as String: kunci,
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var hasil: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &hasil) == errSecSuccess,
              let data = hasil as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

// MARK: - Klien Telegram Bot API

enum TeleError: LocalizedError {
    case pesan(String)
    var errorDescription: String? {
        switch self { case .pesan(let m): return m }
    }
}

final class UploadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    var onProgress: ((Double) -> Void)?
    var data = Data()
    var continuation: CheckedContinuation<Data, Error>?
    func urlSession(_ s: URLSession, task: URLSessionTask,
                    didSendBodyData bytesSent: Int64, totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        onProgress?(Double(totalBytesSent) / Double(totalBytesExpectedToSend))
    }
    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive d: Data) {
        data.append(d)
    }
    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError e: Error?) {
        if let e = e { continuation?.resume(throwing: e) }
        else { continuation?.resume(returning: data) }
        continuation = nil
    }
}

struct Telegram {
    let token: String
    var base: String { "https://api.telegram.org/bot\(token)" }

    private func json(_ data: Data) throws -> [String: Any] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TeleError.pesan("Jawaban Telegram tidak terbaca")
        }
        if (obj["ok"] as? Bool) != true {
            let desc = obj["description"] as? String ?? "gagal tanpa keterangan"
            throw TeleError.pesan("Telegram: \(desc)")
        }
        return obj
    }

    func getMe() async throws -> String {
        let (data, _) = try await URLSession.shared.data(from: URL(string: "\(base)/getMe")!)
        let obj = try json(data)
        let result = obj["result"] as? [String: Any] ?? [:]
        return result["username"] as? String ?? "bot"
    }

    /// Ambil chat ID dari pesan terakhir yang masuk ke bot (sesudah Bos kirim /start).
    func chatIdDariUpdates() async throws -> (id: Int64, nama: String)? {
        let (data, _) = try await URLSession.shared.data(from: URL(string: "\(base)/getUpdates")!)
        let obj = try json(data)
        let hasil = obj["result"] as? [[String: Any]] ?? []
        for item in hasil.reversed() {
            for kunci in ["message", "channel_post", "my_chat_member"] {
                if let msg = item[kunci] as? [String: Any],
                   let chat = msg["chat"] as? [String: Any],
                   let cid = chat["id"] as? NSNumber {
                    let nama = (chat["title"] as? String)
                        ?? (chat["first_name"] as? String)
                        ?? (chat["username"] as? String) ?? "chat"
                    return (cid.int64Value, nama)
                }
            }
        }
        return nil
    }

    func kirimDokumen(chatId: String, fileURL: URL, namaTampil: String, caption: String,
                      onProgress: @escaping (Double) -> Void) async throws -> (fileId: String, messageId: Int) {
        let boundary = "TeleAwan-\(UUID().uuidString)"
        var req = URLRequest(url: URL(string: "\(base)/sendDocument")!)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 3600

        // Badan multipart ditulis ke berkas supaya bisa streaming + progres.
        let bodyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("body-\(UUID().uuidString).bin")
        FileManager.default.createFile(atPath: bodyURL.path, contents: nil)
        let fh = try FileHandle(forWritingTo: bodyURL)
        func tulis(_ s: String) { fh.write(Data(s.utf8)) }
        tulis("--\(boundary)\r\nContent-Disposition: form-data; name=\"chat_id\"\r\n\r\n\(chatId)\r\n")
        tulis("--\(boundary)\r\nContent-Disposition: form-data; name=\"caption\"\r\n\r\n\(caption)\r\n")
        tulis("--\(boundary)\r\nContent-Disposition: form-data; name=\"document\"; filename=\"\(namaTampil)\"\r\n")
        tulis("Content-Type: application/octet-stream\r\n\r\n")
        let sumber = try FileHandle(forReadingFrom: fileURL)
        while true {
            let potong = sumber.readData(ofLength: 1 << 20)
            if potong.isEmpty { break }
            fh.write(potong)
        }
        try? sumber.close()
        tulis("\r\n--\(boundary)--\r\n")
        try? fh.close()
        defer { try? FileManager.default.removeItem(at: bodyURL) }

        let delegate = UploadDelegate()
        delegate.onProgress = onProgress
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        let data: Data = try await withCheckedThrowingContinuation { cont in
            delegate.continuation = cont
            session.uploadTask(with: req, fromFile: bodyURL).resume()
        }
        session.finishTasksAndInvalidate()
        let obj = try json(data)
        let result = obj["result"] as? [String: Any] ?? [:]
        let doc = result["document"] as? [String: Any] ?? [:]
        guard let fileId = doc["file_id"] as? String else {
            throw TeleError.pesan("Telegram tidak mengembalikan file_id, unggahan belum terverifikasi")
        }
        let messageId = (result["message_id"] as? NSNumber)?.intValue ?? 0
        return (fileId, messageId)
    }

    func unduhBagian(fileId: String) async throws -> Data {
        var comps = URLComponents(string: "\(base)/getFile")!
        comps.queryItems = [URLQueryItem(name: "file_id", value: fileId)]
        let (data, _) = try await URLSession.shared.data(from: comps.url!)
        let obj = try json(data)
        let result = obj["result"] as? [String: Any] ?? [:]
        guard let path = result["file_path"] as? String else {
            throw TeleError.pesan("file_path tidak ada dari Telegram")
        }
        let url = URL(string: "https://api.telegram.org/file/bot\(token)/\(path)")!
        let (isi, _) = try await URLSession.shared.data(from: url)
        return isi
    }
}

// MARK: - Toko data

@MainActor
final class Store: ObservableObject {
    @Published var files: [StoredFile] = []
    @Published var folders: [String] = ["Umum", "Foto", "Video", "Dokumen"]
    @Published var jobs: [UploadJob] = []
    @Published var token: String = Keychain.ambil("tokenBot")
    @Published var chatId: String = UserDefaults.standard.string(forKey: "chatId") ?? ""
    @Published var namaBot: String = UserDefaults.standard.string(forKey: "namaBot") ?? ""
    @Published var sedangUnggah = false
    @Published var pesan: String?

    /// Bot API: unggah maks 50 MB, unduh maks 20 MB. Potongan 19 MB supaya bisa diunduh balik.
    let ukuranPotongan: Int64 = 19_000_000

    var siap: Bool { !token.isEmpty && !chatId.isEmpty }
    var totalTersimpan: Int64 { files.reduce(0) { $0 + $1.size } }
    var totalDilegakan: Int64 { files.filter { $0.freed }.reduce(0) { $0 + $1.size } }
    var sisaRuangIPhone: Int64 {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return v?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    private var berkasIndex: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("teleawan-index.json")
    }

    init() { muat() }

    func muat() {
        guard let data = try? Data(contentsOf: berkasIndex),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let f = obj["folders"] as? [String], !f.isEmpty { folders = f }
        if let mentah = obj["files"],
           let d = try? JSONSerialization.data(withJSONObject: mentah),
           let daftar = try? JSONDecoder().decode([StoredFile].self, from: d) {
            files = daftar.sorted { $0.date > $1.date }
        }
    }

    func simpan() {
        let enc = JSONEncoder()
        guard let d = try? enc.encode(files),
              let mentah = try? JSONSerialization.jsonObject(with: d) else { return }
        let obj: [String: Any] = ["folders": folders, "files": mentah]
        if let data = try? JSONSerialization.data(withJSONObject: obj) {
            try? data.write(to: berkasIndex, options: .atomic)
        }
    }

    func simpanPengaturan() {
        Keychain.simpan(token.trimmingCharacters(in: .whitespacesAndNewlines), kunci: "tokenBot")
        token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        UserDefaults.standard.set(chatId.trimmingCharacters(in: .whitespaces), forKey: "chatId")
        chatId = chatId.trimmingCharacters(in: .whitespaces)
    }

    func tambahFolder(_ nama: String) {
        let n = nama.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, !folders.contains(n) else { return }
        folders.append(n)
        simpan()
    }

    // MARK: Unggah

    func antre(url: URL, nama: String, folder: String, assetID: String?) {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        jobs.append(UploadJob(name: nama, size: size, folder: folder, localURL: url, assetID: assetID))
    }

    func jalankanAntrean() async {
        guard siap, !sedangUnggah else { return }
        sedangUnggah = true
        defer { sedangUnggah = false }
        let tele = Telegram(token: token)
        for i in jobs.indices where !jobs[i].selesai && !jobs[i].gagal {
            await unggahSatu(index: i, tele: tele)
        }
    }

    private func unggahSatu(index i: Int, tele: Telegram) async {
        let job = jobs[i]
        do {
            jobs[i].status = "Menyiapkan"
            let potongan = try pecah(url: job.localURL, nama: job.name)
            var parts: [Part] = []
            let total = Double(job.size)
            var terkirim: Int64 = 0
            for (n, potong) in potongan.enumerated() {
                let label = potongan.count > 1 ? " (bagian \(n + 1)/\(potongan.count))" : ""
                jobs[i].status = "Mengunggah\(label)"
                let caption = "📁 \(job.folder)\n\(job.name)\(label)\nTeleAwan"
                let dasar = terkirim
                let hasil = try await tele.kirimDokumen(
                    chatId: chatId, fileURL: potong.url, namaTampil: potong.nama,
                    caption: caption
                ) { [weak self] p in
                    Task { @MainActor in
                        guard let self, i < self.jobs.count else { return }
                        self.jobs[i].progress = total > 0
                            ? min(1, (Double(dasar) + p * Double(potong.size)) / total) : p
                    }
                }
                parts.append(Part(index: n, fileId: hasil.fileId,
                                  messageId: hasil.messageId, size: potong.size))
                terkirim += potong.size
                if potong.url != job.localURL { try? FileManager.default.removeItem(at: potong.url) }
            }
            // Terverifikasi: semua bagian punya file_id dari Telegram.
            let tersimpan = StoredFile(name: job.name, size: job.size, folder: job.folder,
                                       date: Date(), parts: parts, assetID: job.assetID)
            files.insert(tersimpan, at: 0)
            simpan()
            jobs[i].progress = 1
            jobs[i].status = "Terverifikasi di Telegram ✓"
            jobs[i].selesai = true
        } catch {
            jobs[i].status = "Gagal: \(error.localizedDescription)"
            jobs[i].gagal = true
        }
    }

    private func pecah(url: URL, nama: String) throws -> [(url: URL, nama: String, size: Int64)] {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        if size <= ukuranPotongan { return [(url, nama, size)] }
        var hasil: [(URL, String, Int64)] = []
        let sumber = try FileHandle(forReadingFrom: url)
        defer { try? sumber.close() }
        var n = 0
        while true {
            var sisa = ukuranPotongan
            let namaPotong = String(format: "%@.part%03d", nama, n + 1)
            let tujuan = FileManager.default.temporaryDirectory.appendingPathComponent(namaPotong)
            FileManager.default.createFile(atPath: tujuan.path, contents: nil)
            let fh = try FileHandle(forWritingTo: tujuan)
            var tertulis: Int64 = 0
            while sisa > 0 {
                let data = sumber.readData(ofLength: Int(min(Int64(1 << 20), sisa)))
                if data.isEmpty { break }
                fh.write(data)
                tertulis += Int64(data.count)
                sisa -= Int64(data.count)
            }
            try? fh.close()
            if tertulis == 0 {
                try? FileManager.default.removeItem(at: tujuan)
                break
            }
            hasil.append((tujuan, namaPotong, tertulis))
            n += 1
            if tertulis < ukuranPotongan { break }
        }
        return hasil
    }

    func cobaLagi(jobId: UUID) async {
        if let i = jobs.firstIndex(where: { $0.id == jobId }) {
            jobs[i].gagal = false
            jobs[i].progress = 0
            jobs[i].status = "Mengantre"
        }
        await jalankanAntrean()
    }

    func bersihkanSelesai() {
        jobs.removeAll { $0.selesai }
    }

    // MARK: Unduh

    func unduh(_ file: StoredFile, onProgress: @escaping (Double) -> Void) async throws -> URL {
        let tele = Telegram(token: token)
        let tujuan = FileManager.default.temporaryDirectory.appendingPathComponent(file.name)
        try? FileManager.default.removeItem(at: tujuan)
        FileManager.default.createFile(atPath: tujuan.path, contents: nil)
        let fh = try FileHandle(forWritingTo: tujuan)
        defer { try? fh.close() }
        let urut = file.parts.sorted { $0.index < $1.index }
        for (n, part) in urut.enumerated() {
            let data = try await tele.unduhBagian(fileId: part.fileId)
            fh.write(data)
            onProgress(Double(n + 1) / Double(max(1, urut.count)))
        }
        return tujuan
    }

    // MARK: Hapus lokal (melegakan iPhone)

    func hapusDariFoto(_ file: StoredFile) async -> String {
        guard let assetID = file.assetID else {
            return "File ini bukan dari Foto, tidak ada yang dihapus di iPhone."
        }
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else {
            return "Izin Foto belum diberikan. Aktifkan di Pengaturan iPhone → TeleAwan → Foto."
        }
        let aset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil)
        guard aset.count > 0 else {
            tandaiDilegakan(file)
            return "Sudah tidak ada di Foto, dianggap sudah lega."
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(aset)
            }
            tandaiDilegakan(file)
            return "Terhapus dari iPhone, lega \(formatBytes(file.size)). Salinannya aman di Telegram."
        } catch {
            return "Belum terhapus: \(error.localizedDescription)"
        }
    }

    private func tandaiDilegakan(_ file: StoredFile) {
        if let i = files.firstIndex(where: { $0.id == file.id }) {
            files[i].freed = true
            simpan()
        }
    }

    func hapusCatatan(_ file: StoredFile) {
        files.removeAll { $0.id == file.id }
        simpan()
    }

    func pindahFolder(_ file: StoredFile, ke folder: String) {
        if let i = files.firstIndex(where: { $0.id == file.id }) {
            files[i].folder = folder
            simpan()
        }
    }
}
