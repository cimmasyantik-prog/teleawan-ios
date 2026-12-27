import Foundation
import UIKit
import UserNotifications

/// Mesin transfer latar: unggah/unduh memakai URLSession background,
/// jadi tetap berproses saat TeleAwan dilatarbelakangi, layar mati,
/// bahkan aplikasi dihentikan sistem — iOS membangunkan aplikasi lagi
/// saat transfer selesai untuk mencatat hasilnya dan mengirim notifikasi.
/// Batas jujur iOS: kalau Bos menggeser-buang (force-quit) TeleAwan dari
/// multitasking, iOS membatalkan transfer latar yang sedang jalan.
/// Antreannya tersimpan di disk, jadi begitu aplikasi dibuka lagi,
/// unggahan/unduhan yang belum selesai lanjut otomatis dari bagian
/// terakhir yang belum terverifikasi.
final class TransferLatar: NSObject, URLSessionDataDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
    static let bersama = TransferLatar()

    /// Dipasang Store: kunci -> hasil (data jawaban unggah / berkas unduhan).
    var onSelesai: ((String, Result<Data, Error>) -> Void)?
    var onProgres: ((String, Double) -> Void)?
    /// Completion handler dari iOS saat aplikasi dibangunkan untuk
    /// menyelesaikan event sesi latar; wajib dipanggil sesudah semua
    /// event selesai ditangani.
    var penutupEventLatar: (() -> Void)?

    private var dataMasuk: [Int: Data] = [:]
    private let kunci = NSLock()

    private(set) lazy var sesi: URLSession = {
        let cfg = URLSessionConfiguration.background(
            withIdentifier: "com.cimma.teleawan.transfer-latar")
        cfg.sessionSendsLaunchEvents = true
        cfg.isDiscretionary = false
        // Ruang untuk unggahan bersamaan ke api.telegram.org.
        cfg.httpMaximumConnectionsPerHost = 8
        cfg.waitsForConnectivity = true
        cfg.timeoutIntervalForResource = 7 * 24 * 3600
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()

    /// Kunci tugas yang sedang jalan di sesi latar (anti dobel saat
    /// aplikasi dibuka lagi dan antrean dilanjutkan).
    func kunciTugasAktif() async -> Set<String> {
        await withCheckedContinuation { cont in
            sesi.getAllTasks { tugas in
                cont.resume(returning: Set(tugas.compactMap { $0.taskDescription }))
            }
        }
    }

    func unggah(request: URLRequest, bodyURL: URL, kunciTugas: String) {
        let t = sesi.uploadTask(with: request, fromFile: bodyURL)
        t.taskDescription = kunciTugas
        t.resume()
    }

    func unduh(url: URL, kunciTugas: String) {
        let t = sesi.downloadTask(with: url)
        t.taskDescription = kunciTugas
        t.resume()
    }

    // MARK: Delegate

    func urlSession(_ s: URLSession, task: URLSessionTask,
                    didSendBodyData bytesSent: Int64, totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0, let k = task.taskDescription else { return }
        onProgres?(k, Double(totalBytesSent) / Double(totalBytesExpectedToSend))
    }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive d: Data) {
        kunci.lock()
        dataMasuk[dataTask.taskIdentifier, default: Data()].append(d)
        kunci.unlock()
    }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0, let k = downloadTask.taskDescription else { return }
        onProgres?(k, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let k = downloadTask.taskDescription else { return }
        // Berkas sementara dihapus iOS sesudah delegate ini kembali:
        // salin sekarang ke folder unduhan aplikasi.
        let tujuan = FolderAplikasi.unduhan
            .appendingPathComponent(k.replacingOccurrences(of: "|", with: "_") + ".bin")
        try? FileManager.default.removeItem(at: tujuan)
        do {
            try FileManager.default.copyItem(at: location, to: tujuan)
            onSelesai?(k, .success(Data(tujuan.path.utf8)))
        } catch {
            onSelesai?(k, .failure(error))
        }
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError e: Error?) {
        guard let k = task.taskDescription else { return }
        if task is URLSessionDownloadTask {
            // Sukses unduh sudah ditangani didFinishDownloadingTo.
            if let e = e { onSelesai?(k, .failure(e)) }
            return
        }
        kunci.lock()
        let data = dataMasuk.removeValue(forKey: task.taskIdentifier) ?? Data()
        kunci.unlock()
        if let e = e {
            onSelesai?(k, .failure(e))
        } else {
            onSelesai?(k, .success(data))
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async { [weak self] in
            self?.penutupEventLatar?()
            self?.penutupEventLatar = nil
        }
    }
}

/// Folder persisten aplikasi (bukan temporary, tidak dibersihkan iOS).
enum FolderAplikasi {
    static var dokumen: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    static var antrean: URL { buat("antrean-files") }
    static var unduhan: URL { buat("unduhan") }
    private static func buat(_ nama: String) -> URL {
        let u = dokumen.appendingPathComponent(nama)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
}

/// Lampiran logo TeleAwan untuk notifikasi, supaya gambar yang
/// tampil di notifikasi jelas logo awan Telegram — bukan grid kotak
/// placeholder. Ikon kecil di kiri notifikasi tetap ikon aplikasi
/// dari asset catalog (semua ukuran, termasuk 20pt untuk notifikasi,
/// plus berkas ikon lepas di bundel).
func lampiranIkonNotifikasi() -> UNNotificationAttachment? {
    guard let gambar = UIImage(named: "LogoTeleAwan"),
          let data = gambar.jpegData(compressionQuality: 0.9) else { return nil }
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("teleawan-ikon-\(UUID().uuidString).jpg")
    do {
        try data.write(to: url)
        return try UNNotificationAttachment(identifier: "ikon-teleawan",
                                            url: url, options: nil)
    } catch {
        return nil
    }
}

/// Notifikasi lokal selesai/gagal transfer.
func kabariTransfer(judul: String, isi: String) {
    let konten = UNMutableNotificationContent()
    konten.title = judul
    konten.body = isi
    konten.sound = .default
    if let lampiran = lampiranIkonNotifikasi() {
        konten.attachments = [lampiran]
    }
    let req = UNNotificationRequest(identifier: UUID().uuidString,
                                    content: konten, trigger: nil)
    UNUserNotificationCenter.current().add(req)
}
