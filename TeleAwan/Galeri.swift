import SwiftUI
import AVKit
import AVFoundation
import Photos

/// Galeri TeleAwan seperti galeri iPhone: grid thumbnail foto/video,
/// pratinjau penuh (foto bisa dizoom, video diputar), dan tombol
/// bagikan untuk mengirim ke aplikasi lain lewat share sheet iOS.
/// Thumbnail dibuat dari berkas saat diantrekan dan disimpan di
/// aplikasi; untuk file lama diambil dari Foto iPhone bila masih ada,
/// atau dari hasil unduhan. File yang salinannya hanya di Telegram
/// tampil sebagai ubin ikon sampai diunduh — jujur, tidak mengarang
/// gambar yang tidak ada.
enum Thumbnail {
    static var folder: URL {
        let u = FolderAplikasi.dokumen.appendingPathComponent("thumbs")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    static func url(untuk id: UUID) -> URL {
        folder.appendingPathComponent("\(id.uuidString).jpg")
    }
    static func ada(untuk id: UUID) -> Bool {
        FileManager.default.fileExists(atPath: url(untuk: id).path)
    }
    static func simpan(_ gambar: UIImage, untuk id: UUID) {
        if let data = gambar.jpegData(compressionQuality: 0.75) {
            try? data.write(to: url(untuk: id), options: .atomic)
        }
    }
    static func pindah(dari: UUID, ke: UUID) {
        let a = url(untuk: dari), b = url(untuk: ke)
        if FileManager.default.fileExists(atPath: a.path) {
            try? FileManager.default.removeItem(at: b)
            try? FileManager.default.moveItem(at: a, to: b)
        }
    }

    /// Buat thumbnail dari berkas foto/video lokal (maks 480px).
    static func buat(dariBerkas url: URL, nama: String) -> UIImage? {
        let ext = (nama as NSString).pathExtension.lowercased()
        if ["mp4", "mov", "m4v", "avi", "mkv"].contains(ext) {
            let aset = AVURLAsset(url: url)
            let gen = AVAssetImageGenerator(asset: aset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 480, height: 480)
            if let cg = try? gen.copyCGImage(at: CMTime(seconds: 0.5, preferredTimescale: 600),
                                             actualTime: nil) {
                return UIImage(cgImage: cg)
            }
            return nil
        }
        guard let gambar = UIImage(contentsOfFile: url.path) else { return nil }
        let maks: CGFloat = 480
        let skala = min(1, maks / max(gambar.size.width, gambar.size.height))
        if skala >= 1 { return gambar }
        let ukuran = CGSize(width: gambar.size.width * skala,
                            height: gambar.size.height * skala)
        return UIGraphicsImageRenderer(size: ukuran).image { _ in
            gambar.draw(in: CGRect(origin: .zero, size: ukuran))
        }
    }

    /// Thumbnail dari aset Foto iPhone (bila aslinya masih ada).
    static func dariFoto(assetID: String) async -> UIImage? {
        let aset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil)
        guard let a = aset.firstObject else { return nil }
        return await withCheckedContinuation { cont in
            let opsi = PHImageRequestOptions()
            opsi.isSynchronous = false
            opsi.deliveryMode = .highQualityFormat
            var sudah = false
            PHImageManager.default().requestImage(
                for: a, targetSize: CGSize(width: 480, height: 480),
                contentMode: .aspectFill, options: opsi) { gambar, _ in
                if !sudah { sudah = true; cont.resume(returning: gambar) }
            }
        }
    }
}

extension Store {
    /// Pastikan thumbnail file ini ada; dibuat dari hasil unduhan atau
    /// Foto iPhone bila memungkinkan.
    func siapkanThumbnail(_ file: StoredFile) async {
        if Thumbnail.ada(untuk: file.id) { return }
        if let hasil = urlHasilUnduhan(file),
           let gambar = Thumbnail.buat(dariBerkas: hasil, nama: file.name) {
            Thumbnail.simpan(gambar, untuk: file.id)
            objectWillChange.send()
            return
        }
        if let assetID = file.assetID, !file.freed,
           let gambar = await Thumbnail.dariFoto(assetID: assetID) {
            Thumbnail.simpan(gambar, untuk: file.id)
            objectWillChange.send()
        }
    }

    /// Berkas lokal siap dibagikan ke aplikasi lain: hasil unduhan bila
    /// ada, kalau tidak ekspor dari Foto iPhone bila aslinya masih ada.
    func berkasUntukBagikan(_ file: StoredFile) async -> URL? {
        if let hasil = urlHasilUnduhan(file) { return hasil }
        guard let assetID = file.assetID, !file.freed else { return nil }
        let aset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil)
        guard let a = aset.firstObject,
              let sumber = PHAssetResource.assetResources(for: a).first else { return nil }
        let tujuan = FolderAplikasi.unduhan.appendingPathComponent(file.name)
        try? FileManager.default.removeItem(at: tujuan)
        do {
            try await PHAssetResourceManager.default()
                .writeData(for: sumber, toFile: tujuan, options: nil)
            return tujuan
        } catch {
            return nil
        }
    }
}

/// Satu ubin galeri: thumbnail penuh kotak, lencana video/lega, nama.

/// Suara video wajib bunyi walau saklar senyap iPhone menyala:
/// kategori .playback memang mengabaikan saklar senyap, asal sesi
/// audio diaktifkan SEBELUM pemutar jalan dan pemutar tidak dimute.
/// Dipanggil di semua jalur putar (lokal, streaming, selesai unduh).
func aktifkanSuaraVideo(_ pemutar: AVPlayer? = nil) {
    let sesi = AVAudioSession.sharedInstance()
    try? sesi.setCategory(.playback, mode: .moviePlayback, options: [])
    try? sesi.setActive(true, options: [])
    pemutar?.isMuted = false
    pemutar?.volume = 1
}

struct UbinGaleri: View {
    @EnvironmentObject var store: Store
    let file: StoredFile
    var body: some View {
        GeometryReader { geo in
        ZStack(alignment: .bottomLeading) {
            if let gambar = UIImage(contentsOfFile: Thumbnail.url(untuk: file.id).path) {
                Image(uiImage: gambar)
                    .resizable().scaledToFill()
                    .frame(width: geo.size.width, height: geo.size.width)
                    .clipped()
            } else {
                ZStack {
                    Color.white.opacity(0.07)
                    VStack(spacing: 6) {
                        Image(systemName: file.icon)
                            .font(.system(size: 34)).foregroundStyle(biruTele)
                        Text(file.isVideo ? "Video di Telegram"
                             : (file.isImage ? "Foto di Telegram" : "File di Telegram"))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            LinearGradient(colors: [.clear, .black.opacity(0.65)],
                           startPoint: .center, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 1) {
                Text(file.name).font(.caption2.bold()).lineLimit(1)
                Text(formatBytes(file.size)).font(.caption2).foregroundStyle(.white.opacity(0.8))
            }
            .padding(8)
            if file.isVideo {
                Image(systemName: "play.circle.fill")
                    .font(.title).foregroundStyle(.white)
                    .shadow(radius: 4)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if file.freed {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .padding(6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
        }
        .frame(width: geo.size.width, height: geo.size.width)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .clipped()
        }
        .aspectRatio(1, contentMode: .fit)
        .task { await store.siapkanThumbnail(file) }
    }
}

/// Pratinjau penuh seperti galeri iPhone: foto zoom, video putar,
/// bagikan ke aplikasi lain, unduh di latar bila belum ada lokal.
struct PratinjauView: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) var dismiss
    let file: StoredFile
    @State private var berkasBagikan: URL?
    @State private var tampilBagikan = false
    @State private var kabar: String?
    @State private var skala: CGFloat = 1
    @State private var skalaTerakhir: CGFloat = 1
    @State private var pemutar: AVPlayer?
    @State private var streaming: PemutarStreaming?
    @State private var memuatVideo = false
    @State private var kabarVideo: String?

    var segar: StoredFile { store.files.first(where: { $0.id == file.id }) ?? file }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                isi
                VStack {
                    Spacer()
                    panelBawah
                }
            }
            .navigationTitle(segar.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Tutup") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await bagikan() }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
            }
            .sheet(isPresented: $tampilBagikan) {
                if let berkasBagikan { BagikanView(items: [berkasBagikan]) }
            }
            .task { await siapkanPemutar() }
            .onDisappear { pemutar?.pause(); pemutar = nil; streaming = nil }
            .onChange(of: store.unduhan[segar.id]?.selesai) { _, selesai in
                // Video banyak bagian: begitu unduhan latar selesai,
                // langsung diputar di sini tanpa Bos menekan apa pun.
                if selesai == true, segar.isVideo, pemutar == nil,
                   let hasil = store.urlHasilUnduhan(segar) {
                    kabarVideo = nil
                    putar(url: hasil)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    @ViewBuilder var isi: some View {
        if segar.isVideo, let pemutar {
            VideoPlayer(player: pemutar)
                .ignoresSafeArea(edges: .horizontal)
        } else if segar.isVideo, memuatVideo {
            VStack(spacing: 14) {
                ProgressView().tint(.white).scaleEffect(1.4)
                Text(kabarVideo ?? "Memuat video langsung dari Telegram…")
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).padding(.horizontal, 32)
            }
        } else if let hasil = store.urlHasilUnduhan(segar), segar.isImage,
                  let gambar = UIImage(contentsOfFile: hasil.path) {
            Image(uiImage: gambar)
                .resizable().scaledToFit()
                .scaleEffect(skala)
                .gesture(MagnificationGesture()
                    .onChanged { skala = max(1, skalaTerakhir * $0) }
                    .onEnded { _ in skalaTerakhir = skala })
                .onTapGesture(count: 2) {
                    skala = skala > 1 ? 1 : 2.5
                    skalaTerakhir = skala
                }
        } else if let gambar = UIImage(contentsOfFile: Thumbnail.url(untuk: segar.id).path) {
            VStack(spacing: 14) {
                Image(uiImage: gambar)
                    .resizable().scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal)
                Text(segar.isVideo
                     ? (kabarVideo ?? "Menyiapkan streaming langsung dari Telegram…")
                     : "Ini thumbnail-nya. Unduh dulu di latar untuk ukuran penuh dan membagikannya.")
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).padding(.horizontal, 32)
            }
        } else {
            VStack(spacing: 12) {
                Image(systemName: segar.icon)
                    .font(.system(size: 64)).foregroundStyle(biruTele)
                Text("\(segar.name)\n\(formatBytes(segar.size)) · 📁 \(segar.folder)")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary)
                Text("Salinannya ada di Telegram. Unduh di latar untuk melihat dan membagikannya.")
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).padding(.horizontal, 32)
            }
        }
    }

    var panelBawah: some View {
        VStack(spacing: 10) {
            if let u = store.unduhan[segar.id], !u.selesai {
                ProgressView(value: u.progres).tint(u.gagal ? .red : biruTele)
                Text(u.gagal ? u.status
                     : "\(u.status) — \(Int(u.progres * 100))%, boleh tutup aplikasi")
                    .font(.caption).foregroundStyle(u.gagal ? .red : .secondary)
            }
            if let kabarVideo, pemutar != nil {
                Text(kabarVideo).font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            if let kabar {
                Text(kabar).font(.caption).foregroundStyle(.yellow)
                    .multilineTextAlignment(.center)
            }
            HStack(spacing: 12) {
                Button {
                    store.mulaiUnduhLatar(segar)
                } label: {
                    Label("Unduh di latar", systemImage: "arrow.down.circle.fill")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent).tint(biruTele)
                .disabled(store.unduhan[segar.id].map { !$0.selesai && !$0.gagal } ?? false)
                Button {
                    Task { await bagikan() }
                } label: {
                    Label("Kirim ke aplikasi lain", systemImage: "square.and.arrow.up.fill")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent).tint(.green)
            }
            .font(.subheadline.bold())
        }
        .padding()
        .background(.black.opacity(0.55))
    }

    func putar(url: URL) {
        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = 5
        let p = AVPlayer(playerItem: item)
        p.automaticallyWaitsToMinimizeStalling = true
        aktifkanSuaraVideo(p)
        pemutar = p
        p.play()
    }

    /// Video langsung streaming diputar di aplikasi TANPA unduh
    /// penuh dulu dan tanpa menyimpan permanen di iPhone, termasuk
    /// video besar banyak bagian: pemutar meminta byte seperlunya
    /// dan hanya potongan Telegram yang memuat byte itu yang diambil
    /// (lihat Streaming.swift). Salinan lokal yang memang sudah ada
    /// tetap diputar dari iPhone.
    func siapkanPemutar() async {
        await store.siapkanThumbnail(segar)
        guard segar.isVideo else { return }
        aktifkanSuaraVideo()
        if let hasil = store.urlHasilUnduhan(segar) {
            kabarVideo = "Diputar dari salinan yang sudah ada di iPhone."
            putar(url: hasil)
            return
        }
        let ext = (segar.name as NSString).pathExtension.lowercased()
        guard ["mp4", "mov", "m4v"].contains(ext) else {
            kabarVideo = "Format .\(ext) tidak bisa diputar langsung oleh iPhone Bos. Tekan Unduh di latar, sesudah selesai bisa dikirim ke aplikasi pemutar lain."
            return
        }
        guard !store.token.isEmpty, !segar.parts.isEmpty else {
            kabarVideo = "Token bot belum diisi di tab Atur, jadi belum bisa streaming dari Telegram."
            return
        }
        memuatVideo = false
        kabarVideo = segar.parts.count > 1
            ? "Streaming langsung dari Telegram per bagian (\(segar.parts.count) bagian), tanpa unduh penuh dan tidak disimpan di iPhone."
            : "Streaming langsung dari Telegram, tanpa unduh penuh dan tidak disimpan di iPhone."
        let mesin = PemutarStreaming(file: segar, token: store.token)
        streaming = mesin
        let p = mesin.buatPemutar()
        aktifkanSuaraVideo(p)
        pemutar = p
        p.play()
        // Tegaskan lagi sesudah item siap: sesi audio yang sempat
        // diambil aplikasi lain tidak membisukan streaming ini.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if pemutar === p { aktifkanSuaraVideo(p) }
        }
        // Bila streaming ternyata gagal (jaringan/token), katakan
        // jujur dan tawarkan unduh latar — tidak diam membeku.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            if let item = p.currentItem, item.status == .failed {
                kabarVideo = "Streaming gagal (\(item.error?.localizedDescription ?? "tidak diketahui")). Tekan Unduh di latar Bos, video otomatis diputar begitu utuh."
                pemutar = nil
                streaming = nil
            }
        }
    }

    func bagikan() async {
        if let url = await store.berkasUntukBagikan(segar) {
            berkasBagikan = url
            tampilBagikan = true
            kabar = nil
        } else {
            kabar = "Berkasnya belum ada di iPhone. Tekan Unduh di latar dulu Bos, sesudah selesai baru bisa dikirim ke aplikasi lain."
            store.mulaiUnduhLatar(segar)
        }
    }
}
