import Foundation
import UIKit
import Security
import Photos
import UniformTypeIdentifiers
import CryptoKit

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
    var hash: String?         // SHA-256 isi file, untuk cek duplikat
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

struct UploadJob: Codable, Identifiable {
    var id = UUID()
    var name: String
    var size: Int64
    var folder: String
    /// Nama berkas salinan di folder antrean persisten aplikasi.
    var berkasRelatif: String
    var assetID: String?
    var hash: String?
    /// Bagian yang sudah terverifikasi file_id-nya di Telegram;
    /// unggahan dilanjutkan dari bagian berikutnya, tidak mengulang.
    var partsSelesai: [Part] = []
    var progress: Double = 0
    var status: String = "Mengantre"
    var gagal: Bool = false
    var selesai: Bool = false
    /// true bila dari Auto Sync (tunduk pilihan Wi-Fi saja + Jeda).
    /// Opsional supaya antrean lama tetap terbaca.
    var sinkron: Bool? = nil
    /// Berapa kali unggahan ini sudah gagal; yang merah dicoba lagi
    /// otomatis sampai batasnya, tidak menunggu Bos ketuk Coba lagi.
    /// Opsional supaya antrean lama tetap terbaca.
    var percobaan: Int? = nil
    var localURL: URL { FolderAplikasi.antrean.appendingPathComponent(berkasRelatif) }
}

/// Keadaan unduhan latar satu file, tersimpan di disk.
struct UnduhanJob: Codable, Identifiable {
    var id: UUID          // id StoredFile
    var name: String
    var partsTotal: Int
    var bagianSelesai: [Int] = []
    var selesai: Bool = false
    var gagal: Bool = false
    var status: String = "Mengantre unduh di latar"
    var progres: Double = 0
    var berkasHasil: String?   // nama berkas utuh di folder unduhan
}

func formatBytes(_ b: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
}

/// SHA-256 isi berkas, dibaca berpotongan supaya file besar aman.
func hashBerkas(_ url: URL) -> String? {
    guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? fh.close() }
    var hasher = SHA256()
    while true {
        let data = fh.readData(ofLength: 1 << 20)
        if data.isEmpty { break }
        hasher.update(data: data)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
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
    /// Telegram membatasi laju (HTTP 429): tunggu sekian detik.
    case batasTelegram(detik: Int)
    var errorDescription: String? {
        switch self {
        case .pesan(let m): return m
        case .batasTelegram(let d):
            return "Telegram membatasi laju unggahan, menunggu \(d) detik"
        }
    }
}

/// Pembatas unggahan bersamaan: maksimal sekian permintaan
/// sendDocument jalan sekaligus ke Telegram, selebihnya menunggu
/// giliran. Empat bersamaan jauh lebih cepat daripada satu-satu
/// untuk foto/video, tapi tidak membanjiri Bot API.
actor PembatasUnggah {
    private var aktif = 0
    private let maks: Int
    private var penunggu: [CheckedContinuation<Void, Never>] = []
    init(maks: Int) { self.maks = maks }
    func ambil() async {
        if aktif < maks { aktif += 1; return }
        await withCheckedContinuation { penunggu.append($0) }
    }
    func lepas() {
        if penunggu.isEmpty { aktif = max(0, aktif - 1) }
        else { penunggu.removeFirst().resume() }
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
            if (obj["error_code"] as? NSNumber)?.intValue == 429 {
                let params = obj["parameters"] as? [String: Any]
                let tunggu = (params?["retry_after"] as? NSNumber)?.intValue ?? 30
                throw TeleError.batasTelegram(detik: tunggu)
            }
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

    /// Bangun permintaan + badan multipart di berkas persisten, siap
    /// dikirim lewat sesi latar (TransferLatar).
    func buatPermintaanUnggah(chatId: String, fileURL: URL, namaTampil: String,
                              caption: String, namaBody: String,
                              offset: Int64 = 0, panjang: Int64? = nil) throws -> (URLRequest, URL) {
        let boundary = "TeleAwan-\(UUID().uuidString)"
        var req = URLRequest(url: URL(string: "\(base)/sendDocument")!)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 3600
        let bodyURL = FolderAplikasi.antrean.appendingPathComponent(namaBody)
        try? FileManager.default.removeItem(at: bodyURL)
        FileManager.default.createFile(atPath: bodyURL.path, contents: nil)
        let fh = try FileHandle(forWritingTo: bodyURL)
        func tulis(_ t: String) { fh.write(Data(t.utf8)) }
        tulis("--\(boundary)\r\nContent-Disposition: form-data; name=\"chat_id\"\r\n\r\n\(chatId)\r\n")
        tulis("--\(boundary)\r\nContent-Disposition: form-data; name=\"caption\"\r\n\r\n\(caption)\r\n")
        tulis("--\(boundary)\r\nContent-Disposition: form-data; name=\"document\"; filename=\"\(namaTampil)\"\r\n")
        tulis("Content-Type: application/octet-stream\r\n\r\n")
        // Baca langsung irisan berkas aslinya (offset/panjang bagian
        // ini) ke badan multipart — tanpa berkas pecahan perantara,
        // jadi file besar tidak disalin dua kali sebelum naik.
        let sumber = try FileHandle(forReadingFrom: fileURL)
        if offset > 0 { try sumber.seek(toOffset: UInt64(offset)) }
        var sisa = panjang ?? Int64.max
        while sisa > 0 {
            let potong = sumber.readData(ofLength: Int(min(Int64(1 << 20), sisa)))
            if potong.isEmpty { break }
            fh.write(potong)
            sisa -= Int64(potong.count)
        }
        try? sumber.close()
        tulis("\r\n--\(boundary)--\r\n")
        try? fh.close()
        return (req, bodyURL)
    }

    /// Baca file_id + message_id dari jawaban sendDocument.
    func parseHasilUnggah(_ data: Data) throws -> (fileId: String, messageId: Int) {
        let obj = try json(data)
        let result = obj["result"] as? [String: Any] ?? [:]
        let doc = result["document"] as? [String: Any] ?? [:]
        guard let fileId = doc["file_id"] as? String else {
            throw TeleError.pesan("Telegram tidak mengembalikan file_id, unggahan belum terverifikasi")
        }
        let messageId = (result["message_id"] as? NSNumber)?.intValue ?? 0
        return (fileId, messageId)
    }

    /// URL unduh langsung satu bagian (getFile), untuk sesi latar.
    func urlUnduhBagian(fileId: String) async throws -> URL {
        var comps = URLComponents(string: "\(base)/getFile")!
        comps.queryItems = [URLQueryItem(name: "file_id", value: fileId)]
        let (data, _) = try await URLSession.shared.data(from: comps.url!)
        let obj = try json(data)
        let result = obj["result"] as? [String: Any] ?? [:]
        guard let path = result["file_path"] as? String else {
            throw TeleError.pesan("file_path tidak ada dari Telegram")
        }
        return URL(string: "https://api.telegram.org/file/bot\(token)/\(path)")!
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
    @Published var unduhan: [UUID: UnduhanJob] = [:]
    // Mode sinkronisasi (Auto Sync), lihat Sinkron.swift.
    @Published var sinkronAktif: Bool =
        UserDefaults.standard.bool(forKey: "ta.sinkron.aktif")
    @Published var sinkronWifiSaja: Bool =
        UserDefaults.standard.object(forKey: "ta.sinkron.wifiSaja") == nil
        ? true : UserDefaults.standard.bool(forKey: "ta.sinkron.wifiSaja")
    @Published var sinkronJeda: Bool =
        UserDefaults.standard.bool(forKey: "ta.sinkron.jeda")
    /// Bawaan: semua file lama galeri yang belum terunggah ikut naik.
    /// Bos bisa ganti ke "baru saja" di kartu Mode Sinkronisasi.
    @Published var sinkronSemuaLama: Bool =
        UserDefaults.standard.object(forKey: "ta.sinkron.semuaLama") == nil
        ? true : UserDefaults.standard.bool(forKey: "ta.sinkron.semuaLama")
    @Published var statusSinkron: String = "Auto sync mati."
    @Published var menungguSinkron: Int = 0
    @Published var terakhirSinkron: Date? = {
        let t = UserDefaults.standard.double(forKey: "ta.sinkron.terakhir")
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }()
    @Published var diWifi: Bool = false
    var pengamatFoto: PengamatFoto?
    var monitorJaringan: MonitorJaringan?
    var sedangPindaiSinkron = false
    private var penunggu: [String: CheckedContinuation<Result<Data, Error>, Never>] = [:]
    /// Unggahan bersamaan: 4 permintaan ke Telegram sekaligus
    /// (dulu satu-satu, itu sebab sinkron terasa lama sekali).
    static let maksUnggahBersamaan = 4
    private let pembatasUnggah = PembatasUnggah(maks: maksUnggahBersamaan)
    private var jobBerjalan: Set<UUID> = []
    private var jobSudahDicobaPump: Set<UUID> = []
    /// Jeda minimum antar-mulai unggahan, menjaga laju ke Telegram.
    private var unggahBerikutnya = Date.distantPast
    /// Progres tiap bagian yang sedang jalan, untuk persen gabungan
    /// yang benar saat beberapa bagian unggah bersamaan.
    private var progresBagian: [String: Double] = [:]

    /// Bot API: unggah maks 50 MB, unduh maks 20 MB. Potongan 19 MB supaya bisa diunduh balik.
    let ukuranPotongan: Int64 = 19_000_000

    var siap: Bool { !token.isEmpty && !chatId.isEmpty }
    var totalTersimpan: Int64 { files.reduce(0) { $0 + $1.size } }
    var totalDilegakan: Int64 { files.filter { $0.freed }.reduce(0) { $0 + $1.size } }
    @Published var sisaRuangIPhone: Int64 = 0
    @Published var terakhirSegar: Date = Date()
    func hitungSisaRuang() {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        sisaRuangIPhone = v?.volumeAvailableCapacityForImportantUsage ?? 0
    }
    /// Auto refresh pembaruan data: dipanggil berkala, saat aplikasi
    /// aktif, saat ganti tab, dan tarik-untuk-segar. Memastikan tiap
    /// unggahan terverifikasi tercatat di daftar file (statistik
    /// Beranda, File Saya, antrean selalu sinkron), lalu menerbitkan
    /// ulang semua data ke semua layar.
    func segarkanData() {
        hitungSisaRuang()
        var berubah = false
        for job in jobs where job.selesai && !job.partsSelesai.isEmpty {
            let urut = job.partsSelesai.sorted { $0.index < $1.index }
            let idBagian = Set(urut.map(\.fileId))
            if !files.contains(where: { Set($0.parts.map(\.fileId)) == idBagian }) {
                let tersimpan = StoredFile(name: job.name, size: job.size,
                                           folder: job.folder, date: Date(),
                                           parts: urut, assetID: job.assetID,
                                           hash: job.hash)
                files.insert(tersimpan, at: 0)
                Thumbnail.pindah(dari: job.id, ke: tersimpan.id)
                berubah = true
            }
        }
        files.sort { $0.date > $1.date }
        if berubah { simpan() }
        terakhirSegar = Date()
        objectWillChange.send()
    }

    private var berkasIndex: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("teleawan-index.json")
    }

    init() {
        muat()
        hitungSisaRuang()
        muatAntrean()
        muatUnduhan()
        TransferLatar.bersama.onSelesai = { [weak self] kunciTugas, hasil in
            Task { @MainActor in self?.tanganiSelesai(kunciTugas: kunciTugas, hasil: hasil) }
        }
        TransferLatar.bersama.onProgres = { [weak self] kunciTugas, p in
            Task { @MainActor in self?.tanganiProgres(kunciTugas: kunciTugas, p: p) }
        }
        // Lanjutkan antrean/unduhan yang tertinggal (aplikasi sempat
        // ditutup/dihentikan sistem) begitu aplikasi dibuka lagi.
        mulaiSinkronisasi()
        Task { @MainActor in
            await self.lanjutkanUnduhan()
            await self.jalankanAntrean()
            // Unggahan merah peninggalan sesi lalu dicoba lagi otomatis.
            for job in self.jobs where job.gagal && !job.selesai {
                self.jadwalCobaLagiOtomatis(jobId: job.id, jedaDetik: 5)
            }
        }
    }

    func muat() {
        guard let data = try? Data(contentsOf: berkasIndex),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let f = obj["folders"] as? [String], !f.isEmpty { folders = f }
        if let mentah = obj["files"],
           let d = try? JSONSerialization.data(withJSONObject: mentah),
           let daftar = try? JSONDecoder().decode([StoredFile].self, from: d) {
            files = daftar.sorted { $0.date > $1.date }
        }
        // Catatan lama yang salah kategori (mis. video masuk Foto
        // karena folder Foto sedang dipilih) dipindah ke folder
        // sesuai jenisnya.
        var berubah = false
        for i in files.indices {
            let benar = Self.folderSesuaiJenis(nama: files[i].name,
                                               folderPilihan: files[i].folder)
            if benar != files[i].folder { files[i].folder = benar; berubah = true }
        }
        if berubah { simpan() }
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

    private var berkasAntrean: URL {
        FolderAplikasi.dokumen.appendingPathComponent("teleawan-antrean.json")
    }
    private var berkasUnduhan: URL {
        FolderAplikasi.dokumen.appendingPathComponent("teleawan-unduhan.json")
    }
    func simpanAntrean() {
        if let d = try? JSONEncoder().encode(jobs) {
            try? d.write(to: berkasAntrean, options: .atomic)
        }
    }
    func muatAntrean() {
        if let d = try? Data(contentsOf: berkasAntrean),
           let daftar = try? JSONDecoder().decode([UploadJob].self, from: d) {
            jobs = daftar
            var berubah = false
            for i in jobs.indices {
                let benar = Self.folderSesuaiJenis(nama: jobs[i].name,
                                                   folderPilihan: jobs[i].folder)
                if benar != jobs[i].folder { jobs[i].folder = benar; berubah = true }
            }
            if berubah { simpanAntrean() }
        }
    }
    func simpanUnduhan() {
        if let d = try? JSONEncoder().encode(Array(unduhan.values)) {
            try? d.write(to: berkasUnduhan, options: .atomic)
        }
    }
    func muatUnduhan() {
        if let d = try? Data(contentsOf: berkasUnduhan),
           let daftar = try? JSONDecoder().decode([UnduhanJob].self, from: d) {
            unduhan = Dictionary(uniqueKeysWithValues: daftar.map { ($0.id, $0) })
        }
    }

    func simpanPengaturan() {
        Keychain.simpan(token.trimmingCharacters(in: .whitespacesAndNewlines), kunci: "tokenBot")
        token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        UserDefaults.standard.set(chatId.trimmingCharacters(in: .whitespaces), forKey: "chatId")
        chatId = chatId.trimmingCharacters(in: .whitespaces)
    }

    /// Folder bawaan mengikuti jenis file: video selalu masuk Video,
    /// foto selalu masuk Foto, file lain masuk Dokumen. Folder buatan
    /// Bos sendiri tetap dihormati apa adanya.
    static func folderSesuaiJenis(nama: String, folderPilihan: String) -> String {
        let bawaan = ["Umum", "Foto", "Video", "Dokumen"]
        guard bawaan.contains(folderPilihan) else { return folderPilihan }
        let ext = (nama as NSString).pathExtension.lowercased()
        if ["mp4", "mov", "m4v", "avi", "mkv"].contains(ext) { return "Video" }
        if ["jpg", "jpeg", "png", "heic", "heif", "gif", "webp"].contains(ext) { return "Foto" }
        return "Dokumen"
    }

    func tambahFolder(_ nama: String) {
        let n = nama.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, !folders.contains(n) else { return }
        folders.append(n)
        simpan()
    }

    // MARK: Unggah

    func antre(url: URL, nama: String, folder: String, assetID: String?, hash: String? = nil, sinkron: Bool = false, pindahkan: Bool = false) {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        // Ke folder antrean persisten: unggahan latar tetap jalan
        // walau aplikasi ditutup, berkas sementara tidak bisa diandalkan.
        // Berkas sementara hasil ekspor/pilihan cukup DIPINDAH (instan,
        // tanpa menyalin isi) — menyalin file besar itu lambat.
        let id = UUID()
        let relatif = "\(id.uuidString)-\(nama)"
        let tujuan = FolderAplikasi.antrean.appendingPathComponent(relatif)
        try? FileManager.default.removeItem(at: tujuan)
        if !pindahkan || (try? FileManager.default.moveItem(at: url, to: tujuan)) == nil {
            try? FileManager.default.copyItem(at: url, to: tujuan)
        }
        jobs.append(UploadJob(id: id, name: nama, size: size,
                              folder: Self.folderSesuaiJenis(nama: nama, folderPilihan: folder),
                              berkasRelatif: relatif, assetID: assetID, hash: hash,
                              sinkron: sinkron ? true : nil))
        simpanAntrean()
        // Thumbnail dibuat di latar, tidak menahan antrean/ekspor
        // berikutnya (dekode foto/video besar itu berat).
        Task.detached(priority: .utility) {
            if let gambar = Thumbnail.buat(dariBerkas: tujuan, nama: nama) {
                Thumbnail.simpan(gambar, untuk: id)
            }
        }
    }

    /// Mesin antrean: sampai 6 pekerjaan disiapkan sekaligus dan
    /// 4 permintaan unggah benar-benar jalan bersamaan ke Telegram
    /// (dijaga PembatasUnggah, termasuk bagian-bagian file besar).
    /// Dulu satu pekerjaan selesai dulu baru berikutnya mulai —
    /// itu sebab sinkron ratusan foto terasa lama sekali.
    func jalankanAntrean() async {
        guard siap, !sedangUnggah else { return }
        sedangUnggah = true
        defer {
            sedangUnggah = false
            jobSudahDicobaPump.removeAll()
        }
        let tele = Telegram(token: token)
        while true {
            // Isi slot kosong dengan pekerjaan menunggu berikutnya.
            while jobBerjalan.count < 6 {
                guard let job = jobs.first(where: {
                    !$0.selesai && !$0.gagal
                        && !jobBerjalan.contains($0.id)
                        && !jobSudahDicobaPump.contains($0.id)
                        && !($0.sinkron == true && !bolehSinkronSekarang)
                }) else { break }
                jobBerjalan.insert(job.id)
                jobSudahDicobaPump.insert(job.id)
                Task { @MainActor in
                    await self.unggahSatu(jobId: job.id, tele: tele)
                    self.jobBerjalan.remove(job.id)
                }
            }
            let adaMenunggu = jobs.contains {
                !$0.selesai && !$0.gagal
                    && !jobSudahDicobaPump.contains($0.id)
                    && !($0.sinkron == true && !bolehSinkronSekarang)
            }
            if jobBerjalan.isEmpty && !adaMenunggu { break }
            // Pekerjaan baru yang diantrekan selagi mesin jalan
            // (ekspor sinkron berikutnya) langsung ikut diisi.
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    private func indeksJob(_ id: UUID) -> Int? { jobs.firstIndex(where: { $0.id == id }) }

    private func unggahSatu(jobId: UUID, tele: Telegram) async {
        guard let i0 = indeksJob(jobId) else { return }
        let job = jobs[i0]
        let totalBagian = max(1, Int(ceil(Double(max(1, job.size)) / Double(ukuranPotongan))))
        let belum = (0..<totalBagian).filter { n in
            !job.partsSelesai.contains(where: { $0.index == n })
        }
        if belum.isEmpty { selesaikanJob(jobId: jobId); return }
        if let i = indeksJob(jobId) {
            jobs[i].status = totalBagian > 1
                ? "Mengunggah \(Self.maksUnggahBersamaan) bagian bersamaan (\(job.partsSelesai.count)/\(totalBagian) terverifikasi)"
                : "Mengunggah di latar"
            simpanAntrean()
        }
        let aktif = await TransferLatar.bersama.kunciTugasAktif()
        // Bagian-bagian file besar juga jalan bersamaan; pembatas
        // global menjaga total permintaan ke Telegram tetap 4.
        await withTaskGroup(of: Void.self) { group in
            for n in belum {
                group.addTask { @MainActor in
                    await self.unggahBagian(jobId: jobId, bagian: n,
                                            totalBagian: totalBagian,
                                            tele: tele, aktif: aktif)
                }
            }
        }
        guard let i = indeksJob(jobId), !jobs[i].gagal else { return }
        if jobs[i].partsSelesai.count >= totalBagian {
            selesaikanJob(jobId: jobId)
        }
    }

    /// Satu bagian (maks 19 MB) ke Telegram, menunggu giliran
    /// pembatas bersamaan dan jeda laju antar-mulai.
    private func unggahBagian(jobId: UUID, bagian n: Int, totalBagian: Int,
                              tele: Telegram, aktif: Set<String>) async {
        guard let i0 = indeksJob(jobId), !jobs[i0].gagal, !jobs[i0].selesai,
              !jobs[i0].partsSelesai.contains(where: { $0.index == n }) else { return }
        let job = jobs[i0]
        await pembatasUnggah.ambil()
        // Jeda laju: mulai unggahan baru paling cepat tiap 0,3 detik.
        let mulai = max(Date(), unggahBerikutnya)
        unggahBerikutnya = mulai.addingTimeInterval(0.3)
        let jeda = mulai.timeIntervalSinceNow
        if jeda > 0 {
            try? await Task.sleep(nanoseconds: UInt64(jeda * 1_000_000_000))
        }
        guard let i = indeksJob(jobId), !jobs[i].gagal else {
            await pembatasUnggah.lepas()
            return
        }
        let label = totalBagian > 1 ? " (bagian \(n + 1)/\(totalBagian))" : ""
        let kunciTugas = "unggah|\(job.id.uuidString)|\(n)"
        let offset = Int64(n) * ukuranPotongan
        let panjang = min(ukuranPotongan, max(0, job.size - offset))
        let chat = chatId
        let namaPotong = totalBagian > 1
            ? String(format: "%@.part%03d", job.name, n + 1) : job.name
        let hasil: Result<Data, Error> = await withCheckedContinuation { cont in
            penunggu[kunciTugas] = cont
            if aktif.contains(kunciTugas) { return }
            // Badan multipart dibangun di latar (menyalin irisan file),
            // tidak memblokir layar/antrean lain.
            Task.detached(priority: .userInitiated) {
                do {
                    let caption = "📁 \(job.folder)\n\(job.name)\(label)\nTeleAwan"
                    let (req, bodyURL) = try tele.buatPermintaanUnggah(
                        chatId: chat, fileURL: job.localURL,
                        namaTampil: namaPotong, caption: caption,
                        namaBody: "body-\(job.id.uuidString)-\(n).bin",
                        offset: offset, panjang: panjang)
                    TransferLatar.bersama.unggah(request: req, bodyURL: bodyURL,
                                                 kunciTugas: kunciTugas)
                } catch {
                    await MainActor.run {
                        if let c = self.penunggu.removeValue(forKey: kunciTugas) {
                            c.resume(returning: .failure(error))
                        }
                    }
                }
            }
        }
        await pembatasUnggah.lepas()
        // Kegagalan jaringan sudah dicatat tanganiSelesai sebelum
        // penunggu dibangunkan. Kegagalan menyiapkan badan unggahan
        // belum tercatat di mana pun — catat di sini supaya job-nya
        // merah dan dicoba lagi otomatis, bukan macet diam-diam.
        if case .failure = hasil, let i = indeksJob(jobId),
           !jobs[i].gagal, !jobs[i].selesai,
           !jobs[i].partsSelesai.contains(where: { $0.index == n }) {
            catatHasilUnggah(jobId: jobId, partIndex: n, hasil: hasil)
        }
    }

    /// Semua bagian terverifikasi: catat ke daftar file + notifikasi.
    private func selesaikanJob(jobId: UUID) {
        guard let i = indeksJob(jobId), !jobs[i].selesai else { return }
        let job = jobs[i]
        let urut = job.partsSelesai.sorted { $0.index < $1.index }
        guard !urut.isEmpty else { return }
        let idBagian = Set(urut.map(\.fileId))
        if !files.contains(where: { Set($0.parts.map(\.fileId)) == idBagian }) {
            let tersimpan = StoredFile(name: job.name, size: job.size, folder: job.folder,
                                       date: Date(), parts: urut, assetID: job.assetID,
                                       hash: job.hash)
            files.insert(tersimpan, at: 0)
            Thumbnail.pindah(dari: job.id, ke: tersimpan.id)
            simpan()
        }
        jobs[i].progress = 1
        jobs[i].percobaan = 0
        jobs[i].status = "Terverifikasi di Telegram ✓"
        jobs[i].selesai = true
        simpanAntrean()
        try? FileManager.default.removeItem(at: job.localURL)
        segarkanData()
        kabariTransfer(judul: "Unggahan TeleAwan selesai",
                       isi: "\(job.name) (\(formatBytes(job.size))) sudah aman di Telegram.")
    }

    // MARK: Hasil transfer latar (termasuk saat aplikasi dibangunkan iOS)

    private func tanganiProgres(kunciTugas: String, p: Double) {
        let bagian = kunciTugas.split(separator: "|").map(String.init)
        guard bagian.count == 3, let id = UUID(uuidString: bagian[1]),
              let n = Int(bagian[2]) else { return }
        if bagian[0] == "unggah", let i = indeksJob(id) {
            progresBagian[kunciTugas] = p
            let job = jobs[i]
            let sudah = job.partsSelesai.reduce(Int64(0)) { $0 + $1.size }
            var berjalan: Double = 0
            for (k, v) in progresBagian where k.hasPrefix("unggah|\(id.uuidString)|") {
                if let m = Int(k.split(separator: "|").last ?? ""),
                   !job.partsSelesai.contains(where: { $0.index == m }) {
                    berjalan += v * Double(min(ukuranPotongan,
                        max(0, job.size - Int64(m) * ukuranPotongan)))
                }
            }
            jobs[i].progress = job.size > 0
                ? min(1, (Double(sudah) + berjalan) / Double(job.size)) : p
        } else if bagian[0] == "unduh", var u = unduhan[id] {
            u.progres = (Double(u.bagianSelesai.count) + p) / Double(max(1, u.partsTotal))
            unduhan[id] = u
        }
    }

    private func tanganiSelesai(kunciTugas: String, hasil: Result<Data, Error>) {
        let bagian = kunciTugas.split(separator: "|").map(String.init)
        if bagian.count == 3, let id = UUID(uuidString: bagian[1]), let n = Int(bagian[2]) {
            if bagian[0] == "unggah" { catatHasilUnggah(jobId: id, partIndex: n, hasil: hasil) }
            if bagian[0] == "unduh" { catatHasilUnduh(fileId: id, partIndex: n, hasil: hasil) }
        }
        if let cont = penunggu.removeValue(forKey: kunciTugas) {
            cont.resume(returning: hasil)
        }
    }

    private func catatHasilUnggah(jobId: UUID, partIndex n: Int, hasil: Result<Data, Error>) {
        progresBagian.removeValue(forKey: "unggah|\(jobId.uuidString)|\(n)")
        guard let i = indeksJob(jobId) else { return }
        switch hasil {
        case .success(let data):
            do {
                let r = try Telegram(token: token).parseHasilUnggah(data)
                if !jobs[i].partsSelesai.contains(where: { $0.index == n }) {
                    let size = min(ukuranPotongan,
                                   max(0, jobs[i].size - Int64(n) * ukuranPotongan))
                    jobs[i].partsSelesai.append(Part(index: n, fileId: r.fileId,
                                                     messageId: r.messageId, size: size))
                }
                try? FileManager.default.removeItem(
                    at: FolderAplikasi.antrean.appendingPathComponent(
                        "body-\(jobId.uuidString)-\(n).bin"))
                simpanAntrean()
                // Bila aplikasi dibangunkan iOS tanpa antrean berjalan,
                // selesaikan/lanjutkan dari sini.
                let totalBagian = Int(ceil(Double(max(1, jobs[i].size)) / Double(ukuranPotongan)))
                if jobs[i].partsSelesai.count >= totalBagian {
                    selesaikanJob(jobId: jobId)
                } else if !sedangUnggah {
                    Task { await jalankanAntrean() }
                }
            } catch {
                tandaiJobGagal(i, error)
            }
        case .failure(let error):
            // Dibatalkan karena force-quit: bukan gagal permanen,
            // antrean lanjut otomatis saat aplikasi dibuka lagi.
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
                jobs[i].status = "Terhenti, lanjut saat aplikasi dibuka"
                simpanAntrean()
            } else {
                tandaiJobGagal(i, error)
            }
        }
    }

    /// Batas coba lagi otomatis untuk unggahan merah.
    static let maksPercobaanOtomatis = 5

    private func tandaiJobGagal(_ i: Int, _ error: Error) {
        guard !jobs[i].gagal, !jobs[i].selesai else { return }
        if case TeleError.batasTelegram(let detik) = error {
            // Batas laju Telegram: berhenti memulai unggahan baru
            // selama retry_after, lalu coba lagi otomatis. Bukan
            // kegagalan file, jadi tidak menghabiskan jatah percobaan.
            unggahBerikutnya = max(unggahBerikutnya,
                                   Date().addingTimeInterval(Double(detik)))
            jobs[i].gagal = true
            jobs[i].status = "Menunggu batas laju Telegram \(detik) detik, "
                + "lalu lanjut otomatis"
            simpanAntrean()
            jadwalCobaLagiOtomatis(jobId: jobs[i].id, jedaDetik: detik + 2)
            return
        }
        let percobaan = (jobs[i].percobaan ?? 0) + 1
        jobs[i].percobaan = percobaan
        jobs[i].gagal = true
        if percobaan < Self.maksPercobaanOtomatis {
            // Merah tapi belum menyerah: coba lagi otomatis dengan
            // jeda membesar, Bos tidak perlu ketuk Coba lagi.
            let jeda = [15, 30, 60, 120][min(percobaan - 1, 3)]
            jobs[i].status = "Gagal, coba lagi otomatis dalam \(jeda) detik "
                + "(percobaan \(percobaan)/\(Self.maksPercobaanOtomatis)): "
                + error.localizedDescription
            simpanAntrean()
            jadwalCobaLagiOtomatis(jobId: jobs[i].id, jedaDetik: jeda)
        } else {
            jobs[i].status = "Gagal: \(error.localizedDescription)"
            simpanAntrean()
            kabariTransfer(judul: "Unggahan TeleAwan gagal",
                           isi: "\(jobs[i].name): \(error.localizedDescription) "
                               + "Sudah dicoba otomatis \(percobaan) kali, "
                               + "ketuk Coba lagi untuk mencoba lagi.")
        }
    }

    private func jadwalCobaLagiOtomatis(jobId: UUID, jedaDetik: Int) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(jedaDetik) * 1_000_000_000)
            guard let i = indeksJob(jobId), jobs[i].gagal, !jobs[i].selesai,
                  (jobs[i].percobaan ?? 0) < Self.maksPercobaanOtomatis else { return }
            await cobaLagi(jobId: jobId)
        }
    }

    func cobaLagi(jobId: UUID) async {
        if let i = jobs.firstIndex(where: { $0.id == jobId }) {
            // Ketukan manual Bos sesudah batas otomatis habis memberi
            // jatah percobaan baru.
            if (jobs[i].percobaan ?? 0) >= Self.maksPercobaanOtomatis {
                jobs[i].percobaan = 0
            }
            jobs[i].gagal = false
            jobs[i].status = "Mengantre"
            jobSudahDicobaPump.remove(jobId)
            simpanAntrean()
        }
        await jalankanAntrean()
    }

    func bersihkanSelesai() {
        jobs.removeAll { $0.selesai }
        simpanAntrean()
    }

    // MARK: Unduh di latar

    /// Mulai/lanjutkan unduhan latar satu file. Tetap berproses saat
    /// aplikasi dilatarbelakangi/ditutup sistem; selesai ada notifikasi
    /// dan berkas utuhnya tersimpan di folder unduhan aplikasi.
    func mulaiUnduhLatar(_ file: StoredFile) {
        if var u = unduhan[file.id], u.selesai { return }
        if unduhan[file.id] == nil {
            unduhan[file.id] = UnduhanJob(id: file.id, name: file.name,
                                          partsTotal: max(1, file.parts.count))
        } else {
            unduhan[file.id]?.gagal = false
            unduhan[file.id]?.status = "Mengunduh di latar"
        }
        simpanUnduhan()
        Task { await jalankanUnduhan(file) }
    }

    private func lanjutkanUnduhan() async {
        for u in unduhan.values where !u.selesai && !u.gagal {
            if let file = files.first(where: { $0.id == u.id }) {
                await jalankanUnduhan(file)
            }
        }
    }

    private func jalankanUnduhan(_ file: StoredFile) async {
        guard siap else { return }
        // Assertion latar singkat supaya sempat mengambil URL tiap
        // bagian lalu menyerahkannya ke sesi latar iOS.
        var assertion = UIBackgroundTaskIdentifier.invalid
        assertion = UIApplication.shared.beginBackgroundTask(withName: "TeleAwanUnduh") {
            UIApplication.shared.endBackgroundTask(assertion)
        }
        defer { UIApplication.shared.endBackgroundTask(assertion) }
        let tele = Telegram(token: token)
        let aktif = await TransferLatar.bersama.kunciTugasAktif()
        for part in file.parts.sorted(by: { $0.index < $1.index }) {
            guard var u = unduhan[file.id], !u.bagianSelesai.contains(part.index) else { continue }
            let kunciTugas = "unduh|\(file.id.uuidString)|\(part.index)"
            if aktif.contains(kunciTugas) { continue }
            do {
                let url = try await tele.urlUnduhBagian(fileId: part.fileId)
                u.status = "Mengunduh di latar (bagian \(part.index + 1)/\(file.parts.count))"
                unduhan[file.id] = u
                simpanUnduhan()
                TransferLatar.bersama.unduh(url: url, kunciTugas: kunciTugas)
            } catch {
                u.gagal = true
                u.status = "Gagal: \(error.localizedDescription)"
                unduhan[file.id] = u
                simpanUnduhan()
                kabariTransfer(judul: "Unduhan TeleAwan gagal",
                               isi: "\(file.name): \(error.localizedDescription)")
                return
            }
        }
    }

    private func catatHasilUnduh(fileId: UUID, partIndex n: Int, hasil: Result<Data, Error>) {
        guard var u = unduhan[fileId] else { return }
        switch hasil {
        case .success:
            if !u.bagianSelesai.contains(n) { u.bagianSelesai.append(n) }
            u.progres = Double(u.bagianSelesai.count) / Double(max(1, u.partsTotal))
            unduhan[fileId] = u
            simpanUnduhan()
            if u.bagianSelesai.count >= u.partsTotal {
                satukanUnduhan(fileId: fileId)
            }
        case .failure(let error):
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
                u.status = "Terhenti, lanjut saat aplikasi dibuka"
            } else {
                u.gagal = true
                u.status = "Gagal: \(error.localizedDescription)"
                kabariTransfer(judul: "Unduhan TeleAwan gagal",
                               isi: "\(u.name): \(error.localizedDescription)")
            }
            unduhan[fileId] = u
            simpanUnduhan()
        }
    }

    private func satukanUnduhan(fileId: UUID) {
        guard var u = unduhan[fileId], !u.selesai else { return }
        let tujuan = FolderAplikasi.unduhan.appendingPathComponent(u.name)
        try? FileManager.default.removeItem(at: tujuan)
        FileManager.default.createFile(atPath: tujuan.path, contents: nil)
        guard let fh = try? FileHandle(forWritingTo: tujuan) else { return }
        for n in 0..<u.partsTotal {
            let bagianURL = FolderAplikasi.unduhan
                .appendingPathComponent("unduh_\(fileId.uuidString)_\(n).bin")
            if let data = try? Data(contentsOf: bagianURL) {
                fh.write(data)
                try? FileManager.default.removeItem(at: bagianURL)
            }
        }
        try? fh.close()
        u.selesai = true
        u.progres = 1
        u.status = "Selesai, tersimpan di TeleAwan ✓"
        u.berkasHasil = u.name
        unduhan[fileId] = u
        simpanUnduhan()
        kabariTransfer(judul: "Unduhan TeleAwan selesai",
                       isi: "\(u.name) sudah tersimpan, buka TeleAwan untuk membagikan/menyimpannya.")
    }

    func urlHasilUnduhan(_ file: StoredFile) -> URL? {
        guard let u = unduhan[file.id], u.selesai, let nama = u.berkasHasil else { return nil }
        let url = FolderAplikasi.unduhan.appendingPathComponent(nama)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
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

    // MARK: Duplikat

    /// File lama yang sama isinya (hash sama), atau nama+ukuran sama
    /// untuk file lama yang belum punya hash. Juga cek antrean unggah.
    func cariDuplikat(nama: String, size: Int64, hash: String?) -> String? {
        if let hash {
            if let f = files.first(where: { $0.hash == hash }) {
                return "sudah ada sebagai \(f.name) di folder \(f.folder) (\(f.date.formatted(date: .abbreviated, time: .shortened)))"
            }
            if jobs.contains(where: { !$0.selesai && $0.hash == hash }) {
                return "sedang ada di antrean unggah"
            }
        }
        if let f = files.first(where: {
            $0.name.localizedCaseInsensitiveCompare(nama) == .orderedSame && $0.size == size
        }) {
            return "nama dan ukurannya sama dengan \(f.name) di folder \(f.folder) (\(f.date.formatted(date: .abbreviated, time: .shortened)))"
        }
        return nil
    }

    /// Kelompok file duplikat di daftar: hash sama, atau nama+ukuran
    /// sama bila hash belum ada. Tiap kelompok urut terbaru dulu.
    func kelompokDuplikat() -> [[StoredFile]] {
        var grup: [String: [StoredFile]] = [:]
        for f in files {
            let kunci = f.hash.map { "hash:\($0)" }
                ?? "nama:\(f.name.lowercased())|\(f.size)"
            grup[kunci, default: []].append(f)
        }
        return grup.values
            .filter { $0.count > 1 }
            .map { $0.sorted { $0.date > $1.date } }
            .sorted { ($0.first?.name ?? "") < ($1.first?.name ?? "") }
    }

    /// Hapus duplikat satu kelompok, sisakan yang terbaru.
    /// Yang dihapus catatan di daftar aplikasi; file di Telegram tetap.
    func hapusDuplikatSisakanTerbaru(_ kelompok: [StoredFile]) {
        let urut = kelompok.sorted { $0.date > $1.date }
        for f in urut.dropFirst() { hapusCatatan(f) }
    }

    func hapusSemuaDuplikat() {
        for kelompok in kelompokDuplikat() {
            hapusDuplikatSisakanTerbaru(kelompok)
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
