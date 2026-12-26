import Foundation
import AVFoundation
import UniformTypeIdentifiers

/// Streaming video langsung dari Telegram TANPA unduh penuh dulu dan
/// tanpa menyimpan permanen di iPhone.
///
/// Caranya: AVPlayer diberi URL skema khusus `teleawan://`, lalu
/// AVAssetResourceLoaderDelegate ini yang menjawab permintaan byte
/// dari pemutar. File besar di Telegram tersimpan sebagai potongan
/// berurutan per 19 MB; permintaan byte pemutar dipetakan ke potongan
/// yang memuat byte itu, dan hanya rentang byte yang dibutuhkan yang
/// diambil dari Telegram (permintaan Range ke berkas potongan itu).
/// Jadi video mulai diputar begitu potongan pertamanya tiba, geser
/// (seek) ke tengah mengambil potongan tengahnya saja, dan tidak ada
/// berkas video yang tersimpan di iPhone — data hanya singgah di
/// memori selagi diputar lalu hilang.
final class PemutarStreaming: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    private let file: StoredFile
    private let token: String
    private let parts: [Part]
    /// Offset awal tiap potongan di dalam file utuh.
    private let offsets: [Int64]
    private let total: Int64
    private let antrean = DispatchQueue(label: "teleawan.streaming")
    private var urlBagian: [Int: URL] = [:]
    /// Cadangan bila server Telegram mengabaikan Range dan mengirim
    /// satu potongan utuh: potongan terakhir disimpan di memori saja
    /// (maks satu, ±19 MB) supaya permintaan berikutnya tidak
    /// mengunduh ulang. Tidak pernah ditulis ke disk.
    private var cachePotongan: (index: Int, data: Data)?
    private var dibatalkan: Set<ObjectIdentifier> = []
    private let kunci = NSLock()

    init(file: StoredFile, token: String) {
        self.file = file
        self.token = token
        self.parts = file.parts.sorted { $0.index < $1.index }
        var off: [Int64] = []
        var jalan: Int64 = 0
        for p in parts {
            off.append(jalan)
            jalan += p.size
        }
        self.offsets = off
        self.total = file.size > 0 ? file.size : jalan
        super.init()
    }

    /// Buat AVPlayer streaming untuk file ini.
    func buatPemutar() -> AVPlayer {
        let ext = (file.name as NSString).pathExtension.lowercased()
        let url = URL(string: "teleawan://video/\(file.id.uuidString).\(ext.isEmpty ? "mp4" : ext)")!
        let aset = AVURLAsset(url: url)
        aset.resourceLoader.setDelegate(self, queue: antrean)
        let item = AVPlayerItem(asset: aset)
        item.preferredForwardBufferDuration = 8
        let pemutar = AVPlayer(playerItem: item)
        pemutar.automaticallyWaitsToMinimizeStalling = true
        pemutar.isMuted = false
        pemutar.volume = 1
        return pemutar
    }

    // MARK: AVAssetResourceLoaderDelegate

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource
                        loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        Task { await layani(loadingRequest) }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        kunci.lock()
        dibatalkan.insert(ObjectIdentifier(loadingRequest))
        kunci.unlock()
    }

    private func batal(_ req: AVAssetResourceLoadingRequest) -> Bool {
        kunci.lock()
        defer { kunci.unlock() }
        return dibatalkan.contains(ObjectIdentifier(req))
    }

    private func layani(_ req: AVAssetResourceLoadingRequest) async {
        if let info = req.contentInformationRequest {
            let ext = (file.name as NSString).pathExtension.lowercased()
            info.contentType = UTType(filenameExtension: ext)?.identifier
                ?? UTType.mpeg4Movie.identifier
            info.contentLength = total
            info.isByteRangeAccessSupported = true
        }
        guard let dataReq = req.dataRequest else {
            if !batal(req) { req.finishLoading() }
            return
        }
        let mulai = dataReq.currentOffset > 0 ? dataReq.currentOffset
            : dataReq.requestedOffset
        var panjang = dataReq.requestsAllDataToEndOfResource
            ? total - mulai
            : Int64(dataReq.requestedLength)
        // Jawab berpotongan maks 4 MB supaya putaran mulai cepat;
        // pemutar meminta lanjutannya sendiri sesudah ini.
        panjang = min(panjang, 4_000_000)
        guard mulai < total, panjang > 0 else {
            if !batal(req) { req.finishLoading() }
            return
        }
        do {
            let data = try await ambilByte(mulai: mulai, panjang: panjang)
            if batal(req) { return }
            dataReq.respond(with: data)
            req.finishLoading()
        } catch {
            if !batal(req) { req.finishLoading(with: error) }
        }
    }

    /// Ambil rentang byte file utuh, memetakan ke potongan Telegram
    /// yang memuatnya. Rentang yang melintasi batas potongan diambil
    /// dari dua potongan berurutan.
    private func ambilByte(mulai: Int64, panjang: Int64) async throws -> Data {
        var hasil = Data()
        var posisi = mulai
        let akhir = min(total, mulai + panjang)
        while posisi < akhir {
            guard let i = indeksPotongan(untuk: posisi) else { break }
            let dalamPotongan = posisi - offsets[i]
            let sisaPotongan = parts[i].size - dalamPotongan
            let ambil = min(sisaPotongan, akhir - posisi)
            let potong = try await ambilDariPotongan(i, mulai: dalamPotongan,
                                                     panjang: ambil)
            if potong.isEmpty { break }
            hasil.append(potong)
            posisi += Int64(potong.count)
            if Int64(potong.count) < ambil { break }
        }
        if hasil.isEmpty {
            throw TeleError.pesan("Byte video tidak terbaca dari Telegram")
        }
        return hasil
    }

    private func indeksPotongan(untuk posisi: Int64) -> Int? {
        for i in parts.indices.reversed() where posisi >= offsets[i] {
            return i
        }
        return nil
    }

    private func ambilDariPotongan(_ i: Int, mulai: Int64,
                                   panjang: Int64) async throws -> Data {
        kunci.lock()
        if let c = cachePotongan, c.index == i {
            let data = c.data
            kunci.unlock()
            return iris(data, mulai: mulai, panjang: panjang)
        }
        kunci.unlock()

        for percobaan in 0..<2 {
            let url = try await urlUntukPotongan(i, segarkan: percobaan > 0)
            var req = URLRequest(url: url)
            req.setValue("bytes=\(mulai)-\(mulai + panjang - 1)",
                         forHTTPHeaderField: "Range")
            req.timeoutInterval = 60
            let (data, respons) = try await URLSession.shared.data(for: req)
            let kode = (respons as? HTTPURLResponse)?.statusCode ?? 0
            if kode == 206 {
                return data
            }
            if kode == 200 {
                // Server mengabaikan Range: ini satu potongan utuh.
                // Simpan di memori saja, iris yang diminta.
                if Int64(data.count) >= parts[i].size {
                    kunci.lock()
                    cachePotongan = (i, data)
                    kunci.unlock()
                }
                return iris(data, mulai: mulai, panjang: panjang)
            }
            if (kode == 401 || kode == 403 || kode == 404) && percobaan == 0 {
                continue // URL kedaluwarsa: ambil URL baru lalu coba lagi
            }
            throw TeleError.pesan("Telegram menjawab \(kode) saat streaming")
        }
        throw TeleError.pesan("Streaming gagal, URL bagian kedaluwarsa")
    }

    private func iris(_ data: Data, mulai: Int64, panjang: Int64) -> Data {
        let a = Int(mulai)
        guard a < data.count else { return Data() }
        let b = min(data.count, a + Int(panjang))
        return data.subdata(in: a..<b)
    }

    private func urlUntukPotongan(_ i: Int, segarkan: Bool) async throws -> URL {
        kunci.lock()
        if !segarkan, let u = urlBagian[i] {
            kunci.unlock()
            return u
        }
        kunci.unlock()
        let u = try await Telegram(token: token)
            .urlUnduhBagian(fileId: parts[i].fileId)
        kunci.lock()
        urlBagian[i] = u
        kunci.unlock()
        return u
    }
}
