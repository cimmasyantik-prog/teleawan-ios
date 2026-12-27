import Foundation
import Photos
import Network
import BackgroundTasks

/// Mode sinkronisasi (Auto Sync): foto/video baru di iPhone otomatis
/// diunggah ke Telegram tanpa Bos mengetuk apa pun.
///
/// Pemicunya tiga, semuanya otomatis sesudah mode ini dinyalakan:
/// 1. Foto/video baru masuk ke Foto iPhone selagi TeleAwan hidup
///    (pengamat pustaka Foto langsung memindai).
/// 2. TeleAwan dibuka/dibangunkan — yang belum tersinkron langsung
///    diantrekan.
/// 3. Penyegaran latar iOS (BGAppRefreshTask) membangunkan TeleAwan
///    berkala untuk memindai; jadwal pastinya ditentukan iOS.
/// Unggahannya sendiri memakai sesi latar yang sudah ada, jadi tetap
/// berproses walau aplikasi ditutup. Pilihan Wi-Fi saja menahan
/// sinkronisasi sampai tersambung Wi-Fi; Jeda menghentikan antrean
/// sinkron baru sampai dilanjutkan. Batas jujur iOS: aplikasi yang
/// digeser-buang dari multitasking tidak dibangunkan penyegaran latar
/// sampai dibuka lagi sekali.
final class PengamatFoto: NSObject, PHPhotoLibraryChangeObserver {
    var saatBerubah: (() -> Void)?
    func photoLibraryDidChange(_ changeInstance: PHChange) {
        DispatchQueue.main.async { [weak self] in self?.saatBerubah?() }
    }
}

/// Pantau jaringan: tahu apakah sedang di Wi-Fi.
final class MonitorJaringan {
    private let monitor = NWPathMonitor()
    var saatBerubah: ((Bool) -> Void)?
    func mulai() {
        monitor.pathUpdateHandler = { [weak self] jalur in
            let wifi = jalur.status == .satisfied
                && jalur.usesInterfaceType(.wifi)
            DispatchQueue.main.async { self?.saatBerubah?(wifi) }
        }
        monitor.start(queue: DispatchQueue(label: "teleawan.jaringan"))
    }
}

/// Penyegaran latar untuk Auto Sync.
enum SinkronLatar {
    static let idTugas = "com.cimma.teleawan.sinkron"
    static weak var store: Store?

    static func daftar() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: idTugas,
                                        using: nil) { tugas in
            guard let tugas = tugas as? BGAppRefreshTask else {
                tugas.setTaskCompleted(success: false)
                return
            }
            jadwalkan()
            let kerja = Task { @MainActor in
                await store?.pindaiSinkron()
                tugas.setTaskCompleted(success: true)
            }
            tugas.expirationHandler = { kerja.cancel() }
        }
    }

    static func jadwalkan() {
        let req = BGAppRefreshTaskRequest(identifier: idTugas)
        req.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(req)
    }
}

extension Store {
    var bolehSinkronSekarang: Bool {
        sinkronAktif && !sinkronJeda && siap
            && (!sinkronWifiSaja || diWifi)
    }

    /// Dipasang sekali dari init Store.
    func mulaiSinkronisasi() {
        SinkronLatar.store = self
        let monitor = MonitorJaringan()
        monitor.saatBerubah = { [weak self] wifi in
            guard let self else { return }
            let berubah = self.diWifi != wifi
            self.diWifi = wifi
            if berubah && wifi && self.sinkronAktif && !self.sinkronJeda {
                Task { @MainActor in await self.pindaiSinkron() }
            }
        }
        monitor.mulai()
        monitorJaringan = monitor

        let pengamat = PengamatFoto()
        pengamat.saatBerubah = { [weak self] in
            guard let self, self.sinkronAktif, !self.sinkronJeda else { return }
            Task { @MainActor in await self.pindaiSinkron() }
        }
        PHPhotoLibrary.shared().register(pengamat)
        pengamatFoto = pengamat

        perbaruiStatusSinkron()
        if sinkronAktif {
            SinkronLatar.jadwalkan()
            Task { @MainActor in await self.pindaiSinkron() }
        }
    }

    func perbaruiStatusSinkron() {
        if !sinkronAktif {
            statusSinkron = "Auto sync mati. Nyalakan sekali, sesudah itu foto/video baru otomatis naik ke Telegram tanpa ketuk manual."
        } else if sinkronJeda {
            statusSinkron = "Auto sync dijeda Bos. Ketuk Lanjut untuk jalan lagi otomatis."
        } else if !siap {
            statusSinkron = "Auto sync menyala, menunggu token bot dan Chat ID di tab Atur."
        } else if sinkronWifiSaja && !diWifi {
            statusSinkron = "Auto sync menunggu Wi-Fi (pilihan Wi-Fi saja menyala). Begitu tersambung Wi-Fi langsung jalan sendiri."
        } else if menungguSinkron > 0 {
            statusSinkron = "Auto sync jalan \(Store.maksUnggahBersamaan) bersamaan: \(menungguSinkron) foto/video menunggu naik ke Telegram."
        } else {
            statusSinkron = "Auto sync menyala dan semua tersinkron ✓ Foto/video baru langsung naik sendiri."
        }
    }

    func aturSinkron(aktif: Bool) {
        sinkronAktif = aktif
        UserDefaults.standard.set(aktif, forKey: "ta.sinkron.aktif")
        if aktif {
            if UserDefaults.standard.double(forKey: "ta.sinkron.mulai") == 0 {
                UserDefaults.standard.set(Date().timeIntervalSince1970,
                                          forKey: "ta.sinkron.mulai")
            }
            SinkronLatar.jadwalkan()
            Task { @MainActor in
                _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                await self.pindaiSinkron()
            }
        }
        perbaruiStatusSinkron()
    }

    func aturSinkronWifiSaja(_ wifi: Bool) {
        sinkronWifiSaja = wifi
        UserDefaults.standard.set(wifi, forKey: "ta.sinkron.wifiSaja")
        perbaruiStatusSinkron()
        if sinkronAktif && !sinkronJeda {
            Task { @MainActor in await self.pindaiSinkron() }
        }
    }

    func aturSinkronJeda(_ jeda: Bool) {
        sinkronJeda = jeda
        UserDefaults.standard.set(jeda, forKey: "ta.sinkron.jeda")
        perbaruiStatusSinkron()
        if !jeda && sinkronAktif {
            Task { @MainActor in await self.pindaiSinkron() }
        }
    }

    func aturSinkronSemuaLama(_ semua: Bool) {
        sinkronSemuaLama = semua
        UserDefaults.standard.set(semua, forKey: "ta.sinkron.semuaLama")
        if sinkronAktif && !sinkronJeda {
            Task { @MainActor in await self.pindaiSinkron() }
        }
    }

    /// Pindai Foto iPhone sekali, lalu ekspor + unggah berkelompok
    /// sampai habis. Ekspor 4 aset bersamaan dan unggahan 4
    /// bersamaan berjalan tumpang tindih (pipeline), jadi tidak ada
    /// lagi menunggu satu file selesai baru file berikutnya mulai.
    /// Daftar calon diambil SEKALI di awal — dulu seluruh pustaka
    /// Foto dipindai ulang tiap kelompok 10, makin banyak foto
    /// makin lambat. Dipanggil otomatis oleh pengamat Foto,
    /// jaringan Wi-Fi, aplikasi dibuka, dan penyegaran latar.
    func pindaiSinkron() async {
        guard sinkronAktif, !sedangPindaiSinkron else { return }
        guard !sinkronJeda else { perbaruiStatusSinkron(); return }
        guard siap else { perbaruiStatusSinkron(); return }
        if sinkronWifiSaja && !diWifi {
            menungguSinkron = calonSinkron().count
            perbaruiStatusSinkron()
            return
        }
        let izin = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard izin == .authorized || izin == .limited else {
            statusSinkron = "Auto sync butuh izin Foto. Aktifkan di Pengaturan iPhone → TeleAwan → Foto (pilih Semua Foto supaya yang baru ikut tersinkron)."
            return
        }
        sedangPindaiSinkron = true
        defer {
            sedangPindaiSinkron = false
            perbaruiStatusSinkron()
        }
        let semuaCalon = calonSinkron()
        menungguSinkron = semuaCalon.count
        perbaruiStatusSinkron()
        var indeks = 0
        while bolehSinkronSekarang && indeks < semuaCalon.count {
            let kelompok = Array(semuaCalon[indeks..<min(indeks + 20, semuaCalon.count)])
            indeks += kelompok.count
            // Ekspor kelompok ini 4 bersamaan; tiap aset yang siap
            // langsung diantrekan dan mesin unggah dinyalakan, jadi
            // unggahan mulai selagi ekspor sisanya masih jalan.
            var sudahDiproses: [String] = []
            await withTaskGroup(of: (String, Int).self) { group in
                var aktif = 0
                var berikut = 0
                while berikut < kelompok.count || aktif > 0 {
                    while aktif < 4 && berikut < kelompok.count {
                        let aset = kelompok[berikut]
                        berikut += 1
                        aktif += 1
                        group.addTask { @MainActor in
                            let hasil = await self.antrekanAsetSinkron(aset)
                            if hasil > 0 {
                                Task { @MainActor in await self.jalankanAntrean() }
                            }
                            return (aset.localIdentifier, hasil)
                        }
                    }
                    if let (id, hasil) = await group.next() {
                        aktif -= 1
                        // 1 = terantre, 0 = duplikat (selesai diproses),
                        // -1 = ekspor gagal, dicoba lagi pindai berikut.
                        if hasil >= 0 { sudahDiproses.append(id) }
                    }
                }
            }
            tandaiSudahDiproses(sudahDiproses)
            menungguSinkron = max(0, semuaCalon.count - indeks)
                + jobs.filter { $0.sinkron == true && !$0.selesai && !$0.gagal }.count
            perbaruiStatusSinkron()
            // Tekanan balik: jangan ekspor terus sampai salinan
            // sementara menumpuk memenuhi iPhone. Tunggu antrean
            // unggah menyusut, unggahannya tetap jalan 4 bersamaan.
            while bolehSinkronSekarang
                    && jobs.filter({ $0.sinkron == true && !$0.selesai && !$0.gagal }).count > 24 {
                Task { @MainActor in await self.jalankanAntrean() }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        await jalankanAntrean()
        menungguSinkron = jobs.filter {
            $0.sinkron == true && !$0.selesai && !$0.gagal
        }.count
        if menungguSinkron == 0 && indeks >= semuaCalon.count {
            terakhirSinkron = Date()
            UserDefaults.standard.set(terakhirSinkron!.timeIntervalSince1970,
                                      forKey: "ta.sinkron.terakhir")
        }
    }

    /// Aset foto/video yang belum pernah tersinkron/terantre.
    private func calonSinkron() -> [PHAsset] {
        let opsi = PHFetchOptions()
        opsi.sortDescriptors = [NSSortDescriptor(key: "creationDate",
                                                ascending: true)]
        var predikat = "mediaType == %d OR mediaType == %d"
        var argumen: [Any] = [PHAssetMediaType.image.rawValue,
                              PHAssetMediaType.video.rawValue]
        if !sinkronSemuaLama {
            let mulai = UserDefaults.standard.double(forKey: "ta.sinkron.mulai")
            if mulai > 0 {
                predikat = "(\(predikat)) AND creationDate > %@"
                argumen.append(Date(timeIntervalSince1970: mulai))
            }
        }
        opsi.predicate = NSPredicate(format: predikat, argumentArray: argumen)
        let hasil = PHAsset.fetchAssets(with: opsi)
        var dikenal = Set(files.compactMap { $0.assetID })
        dikenal.formUnion(jobs.compactMap { $0.assetID })
        dikenal.formUnion(UserDefaults.standard
            .stringArray(forKey: "ta.sinkron.sudah") ?? [])
        var calon: [PHAsset] = []
        hasil.enumerateObjects { aset, _, _ in
            if !dikenal.contains(aset.localIdentifier) {
                calon.append(aset)
            }
        }
        return calon
    }

    /// Tandai sekelompok aset sekaligus, satu kali tulis — dulu
    /// daftarnya ditulis ulang tiap satu aset.
    private func tandaiSudahDiproses(_ assetIDs: [String]) {
        guard !assetIDs.isEmpty else { return }
        var sudah = UserDefaults.standard.stringArray(forKey: "ta.sinkron.sudah") ?? []
        let dikenal = Set(sudah)
        sudah.append(contentsOf: assetIDs.filter { !dikenal.contains($0) })
        if sudah.count > 20000 { sudah = Array(sudah.suffix(10000)) }
        UserDefaults.standard.set(sudah, forKey: "ta.sinkron.sudah")
    }

    /// Ekspor satu aset Foto lalu masukkan antrean unggah sinkron.
    /// Duplikat isi yang sudah ada di Telegram dilewati otomatis.
    /// Hasil: 1 terantre, 0 duplikat, -1 ekspor gagal (coba lagi).
    private func antrekanAsetSinkron(_ aset: PHAsset) async -> Int {
        let sumberDaya = PHAssetResource.assetResources(for: aset)
        let sumber = sumberDaya.first(where: {
            $0.type == .video || $0.type == .fullSizeVideo
        }) ?? sumberDaya.first(where: {
            $0.type == .photo || $0.type == .fullSizePhoto
        }) ?? sumberDaya.first
        guard let sumber else { return -1 }
        let nama = sumber.originalFilename
        let tujuan = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + "-" + nama)
        let opsi = PHAssetResourceRequestOptions()
        opsi.isNetworkAccessAllowed = true
        do {
            try await PHAssetResourceManager.default()
                .writeData(for: sumber, toFile: tujuan, options: opsi)
        } catch {
            return -1
        }
        defer { try? FileManager.default.removeItem(at: tujuan) }
        // Hash di latar: membaca seluruh isi video besar tidak boleh
        // memblokir ekspor/unggahan lain yang sedang bersamaan.
        let hash = await Task.detached(priority: .userInitiated) {
            hashBerkas(tujuan)
        }.value
        if cariDuplikat(nama: nama,
                        size: (try? FileManager.default
                            .attributesOfItem(atPath: tujuan.path)[.size]
                            as? NSNumber)?.int64Value ?? 0,
                        hash: hash) != nil {
            return 0 // sudah ada di Telegram, tidak diunggah ulang
        }
        antre(url: tujuan, nama: nama,
              folder: aset.mediaType == .video ? "Video" : "Foto",
              assetID: aset.localIdentifier, hash: hash, sinkron: true,
              pindahkan: true)
        return 1
    }
}
