import SwiftUI
import UserNotifications
import PhotosUI
import Photos
import UniformTypeIdentifiers

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        // iOS membangunkan aplikasi saat transfer latar selesai:
        // sentuh sesi latarnya supaya delegate menerima semua event,
        // completion handler dipanggil di urlSessionDidFinishEvents.
        TransferLatar.bersama.penutupEventLatar = completionHandler
        _ = TransferLatar.bersama.sesi
    }
}

@main
struct TeleAwanApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject var store = Store()
    @Environment(\.scenePhase) var fase
    init() {
        UNUserNotificationCenter.current().delegate = DelegateNotifikasi.bersama
        SinkronLatar.daftar()
    }
    var body: some Scene {
        WindowGroup {
            ContentView().environmentObject(store)
                .preferredColorScheme(.dark)
                .onAppear { PengingatSign.mintaIzinDanJadwalkan(); store.segarkanData() }
                .task {
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        store.segarkanData()
                    }
                }
                .onChange(of: fase) { _, f in
                    if f == .active {
                        store.segarkanData()
                        PengingatSign.catatDanJadwalkan()
                        if store.sinkronAktif && !store.sinkronJeda {
                            Task { @MainActor in await store.pindaiSinkron() }
                        }
                    }
                    if f == .background && store.sinkronAktif {
                        SinkronLatar.jadwalkan()
                    }
                }
        }
    }
}

let gradasi = LinearGradient(colors: [Color(red: 0.04, green: 0.09, blue: 0.18),
                                      Color(red: 0.02, green: 0.25, blue: 0.42)],
                             startPoint: .top, endPoint: .bottom)
let biruTele = Color(red: 0.13, green: 0.62, blue: 0.85)

struct ContentView: View {
    @State private var tampilTutorialSign = false
    var body: some View {
        TabView {
            BerandaView()
                .tabItem { Label("Beranda", systemImage: "cloud.fill") }
            FileView()
                .tabItem { Label("File Saya", systemImage: "folder.fill") }
            AturView()
                .tabItem { Label("Atur", systemImage: "gearshape.fill") }
        }
        .tint(biruTele)
        .sheet(isPresented: $tampilTutorialSign) { TutorialSignView() }
        .onReceive(NotificationCenter.default.publisher(
            for: PengingatSign.namaBukaTutorial)) { _ in
            tampilTutorialSign = true
        }
    }
}

// MARK: - Beranda

struct Movie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let tujuan = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + "-" + received.file.lastPathComponent)
            try FileManager.default.copyItem(at: received.file, to: tujuan)
            return Movie(url: tujuan)
        }
    }
}

struct CalonUnggah: Identifiable {
    let id = UUID()
    var url: URL
    var nama: String
    var assetID: String?
    var size: Int64
    var hash: String?
    var keteranganDuplikat: String?
}

struct BerandaView: View {
    @EnvironmentObject var store: Store
    @State private var pilihFoto: [PhotosPickerItem] = []
    @State private var tampilPicker = false
    @State private var tampilImporter = false
    @State private var folderTujuan = "Umum"
    @State private var namaFolderBaru = ""
    @State private var tampilFolderBaru = false
    @State private var menyiapkan = false
    @State private var calonTertahan: [CalonUnggah] = []
    @State private var tampilPeringatanDuplikat = false

    var body: some View {
        NavigationStack {
            ZStack {
                gradasi.ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 16) {
                        kartuStatistik
                        if PengingatSign.sisaHari <= 2 {
                            KartuSignUlang()
                        }
                        if !store.siap {
                            kartuBelumSiap
                        }
                        kartuSinkron
                        kartuUnggah
                        if !store.jobs.isEmpty { kartuAntrean }
                    }
                    .padding()
                }
                .refreshable { store.segarkanData() }
            }
            .onAppear { store.segarkanData() }
            .navigationTitle("TeleAwan")
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
        .photosPicker(isPresented: $tampilPicker, selection: $pilihFoto,
                      matching: .any(of: [.images, .videos]))
        .onChange(of: pilihFoto) { _, items in
            guard !items.isEmpty else { return }
            Task { await terimaFoto(items); pilihFoto = [] }
        }
        .fileImporter(isPresented: $tampilImporter, allowedContentTypes: [.item],
                      allowsMultipleSelection: true) { hasil in
            if case .success(let urls) = hasil { terimaBerkas(urls) }
        }
        .alert("File duplikat terdeteksi", isPresented: $tampilPeringatanDuplikat) {
            Button("Tetap lanjutkan semua") { antrekan(calonTertahan); calonTertahan = [] }
            Button("Lewati yang duplikat") {
                antrekan(calonTertahan.filter { $0.keteranganDuplikat == nil })
                calonTertahan = []
            }
            Button("Batal", role: .cancel) { calonTertahan = [] }
        } message: {
            Text(pesanDuplikat)
        }
        .alert("Folder baru", isPresented: $tampilFolderBaru) {
            TextField("Nama folder", text: $namaFolderBaru)
            Button("Buat") {
                store.tambahFolder(namaFolderBaru)
                folderTujuan = namaFolderBaru.trimmingCharacters(in: .whitespaces)
                namaFolderBaru = ""
            }
            Button("Batal", role: .cancel) { namaFolderBaru = "" }
        }
    }

    var kartuStatistik: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image("LogoTeleAwan")
                    .resizable().scaledToFit()
                    .frame(width: 56, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .shadow(color: biruTele.opacity(0.45), radius: 10, y: 4)
                VStack(alignment: .leading) {
                    Text("Penyimpanan Telegram ta'")
                        .font(.headline)
                    Text(store.namaBot.isEmpty ? "Lewat bot pribadi Bos sendiri"
                         : "Bot @\(store.namaBot)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                statistik("Di Telegram", formatBytes(store.totalTersimpan),
                          "\(store.files.count) file")
                statistik("Sudah lega", formatBytes(store.totalDilegakan),
                          "dihapus dari iPhone")
                statistik("Sisa iPhone", formatBytes(store.sisaRuangIPhone),
                          "ruang bebas")
            }
        }
        .padding()
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 20))
    }

    func statistik(_ judul: String, _ nilai: String, _ bawah: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(judul).font(.caption2).foregroundStyle(.secondary)
            Text(nilai).font(.subheadline.bold())
            Text(bawah).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    var kartuBelumSiap: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Belum terhubung ke Telegram", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow).font(.subheadline.bold())
            Text("Isi token bot dan Chat ID di tab Atur dulu Bos, panduannya ada di sana. Token hanya tersimpan di iPhone ini.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.yellow.opacity(0.12), in: RoundedRectangle(cornerRadius: 20))
    }

    /// Mode sinkronisasi (Auto Sync): nyalakan sekali, sesudah itu
    /// foto/video baru otomatis naik ke Telegram tanpa ketuk manual.
    var kartuSinkron: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                    .font(.title2).foregroundStyle(biruTele)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Mode Sinkronisasi").font(.headline)
                    Text("Auto sync foto/video ke Telegram")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { store.sinkronAktif },
                    set: { store.aturSinkron(aktif: $0) }))
                    .labelsHidden().tint(biruTele)
            }
            Text(store.statusSinkron)
                .font(.caption).foregroundStyle(.secondary)
            if store.sinkronAktif {
                Toggle(isOn: Binding(
                    get: { store.sinkronWifiSaja },
                    set: { store.aturSinkronWifiSaja($0) })) {
                    Label(store.diWifi ? "Wi-Fi saja (sedang di Wi-Fi)"
                          : "Wi-Fi saja (belum di Wi-Fi)",
                          systemImage: "wifi")
                        .font(.subheadline)
                }
                .tint(biruTele)
                Picker("Cakupan", selection: Binding(
                    get: { store.sinkronSemuaLama },
                    set: { store.aturSinkronSemuaLama($0) })) {
                    Text("Baru saja").tag(false)
                    Text("Semua lama + baru").tag(true)
                }
                .pickerStyle(.segmented)
                HStack(spacing: 12) {
                    Button {
                        store.aturSinkronJeda(!store.sinkronJeda)
                    } label: {
                        Label(store.sinkronJeda ? "Lanjut" : "Jeda",
                              systemImage: store.sinkronJeda
                              ? "play.circle.fill" : "pause.circle.fill")
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(store.sinkronJeda ? .green : .orange)
                    Button {
                        Task { await store.pindaiSinkron() }
                    } label: {
                        Label("Sinkronkan sekarang",
                              systemImage: "arrow.triangle.2.circlepath")
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)
                    .disabled(store.sinkronJeda)
                }
                .font(.subheadline.bold())
                if let terakhir = store.terakhirSinkron {
                    Text("Terakhir semua tersinkron: \(terakhir.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            Text("Sesudah dinyalakan, file lama galeri yang belum terunggah ikut naik otomatis (pilihan Semua lama + baru, bisa diganti Baru saja), dan foto/video baru langsung naik sendiri selagi TeleAwan hidup, saat aplikasi dibuka, dan lewat penyegaran latar iOS. Unggahannya lanjut di latar belakang walau aplikasi ditutup. Yang sudah ada di Telegram tidak diunggah ulang.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding()
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 20))
    }

    var kartuUnggah: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Unggah ke Telegram").font(.headline)
            Text("Masuk folder (foto otomatis ke Foto, video ke Video; folder buatan sendiri tetap dipakai):").font(.caption).foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(store.folders, id: \.self) { f in
                        Button(f) { folderTujuan = f }
                            .font(.caption.bold())
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(folderTujuan == f ? biruTele : .white.opacity(0.12),
                                        in: Capsule())
                            .foregroundStyle(.white)
                    }
                    Button {
                        tampilFolderBaru = true
                    } label: {
                        Label("Baru", systemImage: "plus")
                            .font(.caption.bold())
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(.white.opacity(0.12), in: Capsule())
                            .foregroundStyle(.white)
                    }
                }
            }
            HStack(spacing: 12) {
                Button {
                    tampilPicker = true
                } label: {
                    Label("Foto / Video", systemImage: "photo.on.rectangle.angled")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent).tint(biruTele)
                Button {
                    tampilImporter = true
                } label: {
                    Label("File", systemImage: "doc.badge.plus")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
            }
            .disabled(!store.siap || menyiapkan)
            if menyiapkan {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Menyiapkan file…").font(.caption).foregroundStyle(.secondary)
                }
            }
            Text("File besar otomatis dipecah per 19 MB supaya bisa diunduh balik utuh. Unggah dan unduh jalan di latar belakang: aplikasi boleh ditutup/dilatar, tetap berproses dan ada notifikasi kalau selesai atau gagal. Catatan iOS: kalau aplikasi digeser-buang dari multitasking, transfer berhenti dan lanjut otomatis saat aplikasi dibuka lagi. Sesudah terverifikasi di Telegram, Bos bisa hapus aslinya dari iPhone di tab File Saya.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding()
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 20))
    }

    var kartuAntrean: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Antrean unggah").font(.headline)
                Spacer()
                if store.jobs.contains(where: { $0.selesai }) {
                    Button("Bersihkan selesai") { store.bersihkanSelesai() }
                        .font(.caption)
                }
            }
            ForEach(store.jobs) { job in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(job.name).font(.subheadline).lineLimit(1)
                        Spacer()
                        Text(formatBytes(job.size)).font(.caption).foregroundStyle(.secondary)
                    }
                    ProgressView(value: job.progress)
                        .tint(job.gagal ? .red : biruTele)
                    HStack {
                        Text(job.status).font(.caption)
                            .foregroundStyle(job.gagal ? .red : .secondary)
                        Spacer()
                        if job.gagal {
                            Button("Coba lagi") {
                                Task { await store.cobaLagi(jobId: job.id) }
                            }
                            .font(.caption.bold())
                        }
                    }
                }
                .padding(10)
                .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .padding()
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 20))
    }

    var pesanDuplikat: String {
        let dup = calonTertahan.filter { $0.keteranganDuplikat != nil }
        let daftar = dup.prefix(5).map {
            "• \($0.nama) (\(formatBytes($0.size))) — \($0.keteranganDuplikat ?? "")"
        }.joined(separator: "\n")
        let sisa = dup.count > 5 ? "\n…dan \(dup.count - 5) file duplikat lain" : ""
        return "\(dup.count) dari \(calonTertahan.count) file tampaknya duplikat Bos:\n\(daftar)\(sisa)\n\nTetap dilanjutkan unggahnya, atau lewati yang duplikat?"
    }

    /// Cek duplikat dulu: ada yang sama, tanya Bos tetap lanjut atau
    /// lewati. Tidak ada duplikat, langsung antre.
    func prosesCalon(_ calon: [CalonUnggah]) {
        var hasil: [CalonUnggah] = []
        var hashBatch: Set<String> = []
        for var c in calon {
            c.hash = hashBerkas(c.url)
            c.keteranganDuplikat = store.cariDuplikat(nama: c.nama, size: c.size, hash: c.hash)
            if c.keteranganDuplikat == nil, let h = c.hash, hashBatch.contains(h) {
                c.keteranganDuplikat = "sama dengan file lain yang baru Bos pilih ini"
            }
            if let h = c.hash { hashBatch.insert(h) }
            hasil.append(c)
        }
        if hasil.contains(where: { $0.keteranganDuplikat != nil }) {
            calonTertahan = hasil
            tampilPeringatanDuplikat = true
        } else {
            antrekan(hasil)
        }
    }

    func antrekan(_ calon: [CalonUnggah]) {
        for c in calon {
            store.antre(url: c.url, nama: c.nama, folder: folderTujuan,
                        assetID: c.assetID, hash: c.hash, pindahkan: true)
        }
        if !calon.isEmpty { Task { await store.jalankanAntrean() } }
    }

    func ukuranBerkas(_ url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    func terimaFoto(_ items: [PhotosPickerItem]) async {
        menyiapkan = true
        defer { menyiapkan = false }
        var calon: [CalonUnggah] = []
        for item in items {
            let assetID = item.itemIdentifier
            let isVideo = item.supportedContentTypes.contains { $0.conforms(to: .movie) }
            if isVideo, let movie = try? await item.loadTransferable(type: Movie.self) {
                let nama = namaAsli(assetID: assetID) ?? movie.url.lastPathComponent
                calon.append(CalonUnggah(url: movie.url, nama: nama, assetID: assetID,
                                         size: ukuranBerkas(movie.url)))
            } else if let data = try? await item.loadTransferable(type: Data.self) {
                let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
                let nama = namaAsli(assetID: assetID) ?? "Foto-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8)).\(ext)"
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString + "-" + nama)
                try? data.write(to: url)
                calon.append(CalonUnggah(url: url, nama: nama, assetID: assetID,
                                         size: Int64(data.count)))
            }
        }
        prosesCalon(calon)
    }

    func namaAsli(assetID: String?) -> String? {
        guard let assetID else { return nil }
        let aset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil)
        guard let a = aset.firstObject else { return nil }
        return PHAssetResource.assetResources(for: a).first?.originalFilename
    }

    func terimaBerkas(_ urls: [URL]) {
        var calon: [CalonUnggah] = []
        for url in urls {
            let akses = url.startAccessingSecurityScopedResource()
            let tujuan = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
            try? FileManager.default.copyItem(at: url, to: tujuan)
            if akses { url.stopAccessingSecurityScopedResource() }
            calon.append(CalonUnggah(url: tujuan, nama: url.lastPathComponent,
                                     assetID: nil, size: ukuranBerkas(tujuan)))
        }
        prosesCalon(calon)
    }
}

// MARK: - File Saya

struct FileView: View {
    @EnvironmentObject var store: Store
    @State private var cari = ""
    @State private var folderFilter = "Semua"
    @State private var terpilih: StoredFile?
    @State private var pratinjau: StoredFile?
    @State private var modeGaleri = true
    @State private var tampilDuplikat = false

    var tersaring: [StoredFile] {
        store.files.filter { f in
            (folderFilter == "Semua" || f.folder == folderFilter) &&
            (cari.isEmpty || f.name.localizedCaseInsensitiveContains(cari))
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                gradasi.ignoresSafeArea()
                VStack(spacing: 10) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(["Semua"] + store.folders, id: \.self) { f in
                                Button(f) { folderFilter = f }
                                    .font(.caption.bold())
                                    .padding(.horizontal, 12).padding(.vertical, 7)
                                    .background(folderFilter == f ? biruTele : .white.opacity(0.12),
                                                in: Capsule())
                                    .foregroundStyle(.white)
                            }
                        }
                        .padding(.horizontal)
                    }
                    Picker("Tampilan", selection: $modeGaleri) {
                        Label("Galeri", systemImage: "square.grid.3x3.fill").tag(true)
                        Label("Daftar", systemImage: "list.bullet").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                    if tersaring.isEmpty {
                        Spacer()
                        VStack(spacing: 8) {
                            Image(systemName: "cloud").font(.system(size: 48))
                                .foregroundStyle(.secondary)
                            Text(store.files.isEmpty
                                 ? "Belum ada file di Telegram.\nUnggah dari tab Beranda Bos."
                                 : "Tidak ada file yang cocok.")
                                .multilineTextAlignment(.center)
                                .foregroundStyle(.secondary).font(.subheadline)
                        }
                        Spacer()
                    } else if modeGaleri {
                        ScrollView {
                            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                                                GridItem(.flexible(), spacing: 10),
                                                GridItem(.flexible(), spacing: 10)],
                                      spacing: 10) {
                                ForEach(tersaring) { file in
                                    Button { pratinjau = file } label: {
                                        UbinGaleri(file: file)
                                    }
                                    .buttonStyle(.plain)
                                    .contextMenu {
                                        Button("Detail file") { terpilih = file }
                                    }
                                }
                            }
                            .padding(.horizontal)
                            .padding(.bottom, 12)
                        }
                    } else {
                        List(tersaring) { file in
                            Button { terpilih = file } label: { baris(file) }
                                .listRowBackground(Color.white.opacity(0.06))
                        }
                        .scrollContentBackground(.hidden)
                    }
                }
                .padding(.top, 8)
            }
            .onAppear { store.segarkanData() }
            .navigationTitle("File Saya")
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        tampilDuplikat = true
                    } label: {
                        Label("Cek File Duplikat", systemImage: "doc.on.doc.fill")
                    }
                }
            }
            .sheet(isPresented: $tampilDuplikat) {
                DuplikatView().environmentObject(store)
            }
            .searchable(text: $cari, prompt: "Cari nama file")
            .sheet(item: $terpilih) { file in
                DetailView(file: file).environmentObject(store)
            }
            .fullScreenCover(item: $pratinjau) { file in
                PratinjauView(file: file).environmentObject(store)
            }
        }
    }

    func baris(_ file: StoredFile) -> some View {
        HStack(spacing: 12) {
            Image(systemName: file.icon)
                .font(.title3).foregroundStyle(biruTele)
                .frame(width: 36, height: 36)
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name).font(.subheadline).lineLimit(1).foregroundStyle(.white)
                Text("📁 \(file.folder) · \(formatBytes(file.size)) · \(file.date.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption2).foregroundStyle(.secondary)
                if file.freed {
                    Text("Sudah lega dari iPhone ✓").font(.caption2).foregroundStyle(.green)
                } else if file.assetID != nil {
                    Text("Masih ada di Foto iPhone").font(.caption2).foregroundStyle(.yellow)
                }
            }
            Spacer()
            if file.parts.count > 1 {
                Text("\(file.parts.count) bagian").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

/// Cek file duplikat: kelompok file yang sama, opsi hapus duplikat
/// sisakan terbaru, atau hapus satu-satu dari daftar.
struct DuplikatView: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) var dismiss
    @State private var konfirmasiHapusSemua = false
    @State private var kabar: String?

    var kelompok: [[StoredFile]] { store.kelompokDuplikat() }
    var jumlahDuplikat: Int { kelompok.reduce(0) { $0 + $1.count - 1 } }
    var legaDuplikat: Int64 {
        kelompok.reduce(Int64(0)) { total, grup in
            total + grup.dropFirst().reduce(Int64(0)) { $0 + $1.size }
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                gradasi.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if kelompok.isEmpty {
                            VStack(spacing: 10) {
                                Image(systemName: "checkmark.seal.fill")
                                    .font(.system(size: 48)).foregroundStyle(.green)
                                Text("Tidak ada file duplikat Bos ✓")
                                    .font(.headline)
                                Text("Semua \(store.files.count) file di daftar isinya beda-beda.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.top, 60)
                        } else {
                            Text("Ketemu \(kelompok.count) kelompok duplikat, \(jumlahDuplikat) file salinan ekstra (\(formatBytes(legaDuplikat))).")
                                .font(.subheadline)
                            Button(role: .destructive) {
                                konfirmasiHapusSemua = true
                            } label: {
                                Label("Hapus semua duplikat, sisakan terbaru",
                                      systemImage: "trash.fill")
                                    .frame(maxWidth: .infinity).padding(.vertical, 6)
                            }
                            .buttonStyle(.borderedProminent).tint(.red)
                            Text("Yang dihapus catatan duplikatnya dari daftar aplikasi ini Bos. File di Telegram tetap ada, yang tersisa di daftar yang paling baru.")
                                .font(.caption2).foregroundStyle(.secondary)
                            ForEach(Array(kelompok.enumerated()), id: \.offset) { _, grup in
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack {
                                        Text(grup.first?.name ?? "")
                                            .font(.subheadline.bold()).lineLimit(1)
                                        Spacer()
                                        Text("\(grup.count) salinan")
                                            .font(.caption).foregroundStyle(.yellow)
                                    }
                                    ForEach(Array(grup.enumerated()), id: \.element.id) { i, file in
                                        HStack(spacing: 10) {
                                            Image(systemName: file.icon)
                                                .foregroundStyle(biruTele)
                                            VStack(alignment: .leading, spacing: 1) {
                                                Text(i == 0 ? "Terbaru, dipertahankan ✓" : "Duplikat")
                                                    .font(.caption.bold())
                                                    .foregroundStyle(i == 0 ? .green : .yellow)
                                                Text("📁 \(file.folder) · \(formatBytes(file.size)) · \(file.date.formatted(date: .abbreviated, time: .shortened))")
                                                    .font(.caption2).foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                            if i > 0 {
                                                Button(role: .destructive) {
                                                    store.hapusCatatan(file)
                                                    kabar = "Duplikat \(file.name) dihapus dari daftar."
                                                } label: {
                                                    Label("Hapus", systemImage: "trash")
                                                        .font(.caption.bold())
                                                }
                                                .buttonStyle(.bordered).tint(.red)
                                            }
                                        }
                                    }
                                    Button(role: .destructive) {
                                        store.hapusDuplikatSisakanTerbaru(grup)
                                        kabar = "Duplikat \(grup.first?.name ?? "") dihapus, tersisa yang terbaru."
                                    } label: {
                                        Label("Hapus duplikat kelompok ini",
                                              systemImage: "doc.on.doc.fill")
                                            .font(.caption.bold())
                                    }
                                    .buttonStyle(.bordered).tint(.red)
                                }
                                .padding(12)
                                .background(.white.opacity(0.07),
                                            in: RoundedRectangle(cornerRadius: 16))
                            }
                        }
                        if let kabar {
                            Text(kabar).font(.caption).foregroundStyle(.green)
                        }
                    }
                    .padding()
                }
            }
            .navigationTitle("Cek File Duplikat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Tutup") { dismiss() }
                }
            }
            .confirmationDialog("Hapus semua duplikat?",
                                isPresented: $konfirmasiHapusSemua, titleVisibility: .visible) {
                Button("Hapus \(jumlahDuplikat) duplikat, sisakan terbaru", role: .destructive) {
                    store.hapusSemuaDuplikat()
                    kabar = "Semua duplikat dihapus dari daftar, tersisa yang terbaru tiap file."
                }
                Button("Batal", role: .cancel) {}
            } message: {
                Text("Catatan duplikatnya hilang dari daftar aplikasi ini. File di Telegram tetap ada Bos.")
            }
        }
    }
}

struct DetailView: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) var dismiss
    let file: StoredFile
    @State private var berkasUnduhan: URL?
    @State private var tampilBagikan = false
    @State private var kabar: String?
    @State private var konfirmasiHapusLokal = false
    @State private var konfirmasiHapusCatatan = false

    var segar: StoredFile {
        store.files.first(where: { $0.id == file.id }) ?? file
    }

    var body: some View {
        NavigationStack {
            ZStack {
                gradasi.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack(spacing: 14) {
                            Image(systemName: segar.icon)
                                .font(.system(size: 40)).foregroundStyle(biruTele)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(segar.name).font(.headline)
                                Text("\(formatBytes(segar.size)) · 📁 \(segar.folder)")
                                    .font(.caption).foregroundStyle(.secondary)
                                Text("Terunggah \(segar.date.formatted(date: .abbreviated, time: .shortened)) · \(segar.parts.count) bagian di Telegram")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        if let u = store.unduhan[segar.id], !u.selesai {
                            VStack(alignment: .leading, spacing: 4) {
                                ProgressView(value: u.progres)
                                    .tint(u.gagal ? .red : biruTele)
                                Text(u.gagal ? u.status
                                     : "\(u.status) — \(Int(u.progres * 100))%. Boleh tutup aplikasi, tetap berproses dan ada notifikasi kalau selesai.")
                                    .font(.caption)
                                    .foregroundStyle(u.gagal ? .red : .secondary)
                            }
                        }
                        if let hasil = store.urlHasilUnduhan(segar) {
                            Button {
                                berkasUnduhan = hasil
                                tampilBagikan = true
                            } label: {
                                Label("Simpan / Bagikan hasil unduhan", systemImage: "square.and.arrow.up.fill")
                                    .frame(maxWidth: .infinity).padding(.vertical, 6)
                            }
                            .buttonStyle(.borderedProminent).tint(.green)
                        }
                        Button {
                            store.mulaiUnduhLatar(segar)
                        } label: {
                            Label(store.unduhan[segar.id]?.gagal == true
                                  ? "Coba unduh lagi di latar" : "Unduh kembali di latar",
                                  systemImage: "arrow.down.circle.fill")
                                .frame(maxWidth: .infinity).padding(.vertical, 6)
                        }
                        .buttonStyle(.borderedProminent).tint(biruTele)
                        .disabled(store.unduhan[segar.id].map { !$0.selesai && !$0.gagal } ?? false)

                        if segar.assetID != nil && !segar.freed {
                            Button(role: .destructive) {
                                konfirmasiHapusLokal = true
                            } label: {
                                Label("Hapus dari iPhone, legakan \(formatBytes(segar.size))",
                                      systemImage: "trash.fill")
                                    .frame(maxWidth: .infinity).padding(.vertical, 6)
                            }
                            .buttonStyle(.bordered)
                            Text("Aman Bos: salinannya sudah terverifikasi di Telegram, bisa diunduh kembali kapan saja dari sini.")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        if segar.freed {
                            Label("Sudah lega dari iPhone ✓", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green).font(.subheadline)
                        }
                        Menu {
                            ForEach(store.folders, id: \.self) { f in
                                Button("Pindah ke \(f)") { store.pindahFolder(segar, ke: f) }
                            }
                        } label: {
                            Label("Pindah folder", systemImage: "folder")
                        }
                        Button(role: .destructive) {
                            konfirmasiHapusCatatan = true
                        } label: {
                            Label("Hapus catatan dari daftar", systemImage: "list.bullet")
                        }
                        Text("Hapus catatan hanya menghilangkan dari daftar aplikasi ini, file di Telegram tetap ada.")
                            .font(.caption2).foregroundStyle(.secondary)
                        if let kabar {
                            Text(kabar).font(.caption).foregroundStyle(.yellow)
                        }
                    }
                    .padding()
                }
            }
            .navigationTitle("Detail File")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Tutup") { dismiss() }
                }
            }
            .sheet(isPresented: $tampilBagikan) {
                if let berkasUnduhan {
                    BagikanView(items: [berkasUnduhan])
                }
            }
            .confirmationDialog("Hapus asli dari Foto iPhone?",
                                isPresented: $konfirmasiHapusLokal, titleVisibility: .visible) {
                Button("Hapus, legakan \(formatBytes(segar.size))", role: .destructive) {
                    Task { kabar = await store.hapusDariFoto(segar) }
                }
                Button("Batal", role: .cancel) {}
            } message: {
                Text("Salinannya sudah terverifikasi di Telegram Bos.")
            }
            .confirmationDialog("Hapus catatan dari daftar?",
                                isPresented: $konfirmasiHapusCatatan, titleVisibility: .visible) {
                Button("Hapus catatan", role: .destructive) {
                    store.hapusCatatan(segar)
                    dismiss()
                }
                Button("Batal", role: .cancel) {}
            }
        }
    }

}

struct BagikanView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

// MARK: - Atur

struct AturView: View {
    @EnvironmentObject var store: Store
    @State private var kabar: String?
    @State private var sibuk = false

    var body: some View {
        NavigationStack {
            ZStack {
                gradasi.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        panduan
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Token bot").font(.headline)
                            SecureField("Tempel token dari BotFather", text: $store.token)
                                .textFieldStyle(.roundedBorder)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                            Text("Chat ID tujuan").font(.headline)
                            HStack {
                                TextField("Contoh 123456789", text: $store.chatId)
                                    .textFieldStyle(.roundedBorder)
                                    .keyboardType(.numbersAndPunctuation)
                                    .autocorrectionDisabled()
                                Button("Ambil otomatis") {
                                    Task { await ambilChatId() }
                                }
                                .buttonStyle(.bordered)
                                .disabled(store.token.isEmpty || sibuk)
                            }
                            Text("Sesudah Bos kirim /start ke bot ta' di Telegram, tekan Ambil otomatis. Atau pakai ID channel pribadi yang bot-nya jadi admin.")
                                .font(.caption2).foregroundStyle(.secondary)
                            Button {
                                Task { await uji() }
                            } label: {
                                if sibuk { ProgressView() }
                                else {
                                    Label("Simpan + Uji Koneksi", systemImage: "checkmark.seal.fill")
                                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                                }
                            }
                            .buttonStyle(.borderedProminent).tint(biruTele)
                            .disabled(store.token.isEmpty || sibuk)
                            if let kabar {
                                Text(kabar).font(.caption).foregroundStyle(.yellow)
                            }
                            if store.siap {
                                Label("Terhubung\(store.namaBot.isEmpty ? "" : " ke @\(store.namaBot)") ✓",
                                      systemImage: "checkmark.circle.fill")
                                    .foregroundStyle(.green).font(.subheadline.bold())
                            }
                        }
                        .padding()
                        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 20))
                        KartuSignUlang()
                        Text("Token hanya tersimpan di Keychain iPhone ini, tidak dikirim ke mana-mana selain api.telegram.org. File Bos masuk ke chat bot/channel pribadi ta' sendiri di Telegram.")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    .padding()
                }
            }
            .navigationTitle("Atur Telegram")
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
    }

    var panduan: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Cara menyiapkan bot, sekali saja").font(.headline)
            langkah(1, "Di Telegram, buka @BotFather, kirim /newbot, ikuti sampai dapat token.")
            langkah(2, "Tempel token-nya di bawah ini.")
            langkah(3, "Buka bot baru ta' di Telegram, tekan Start atau kirim /start.")
            langkah(4, "Kembali ke sini, tekan Ambil otomatis, lalu Simpan + Uji Koneksi.")
            langkah(5, "Selesai. Unggah dari tab Beranda, file masuk ke chat bot itu di Telegram ta'.")
            Text("Catatan jujur: bot Telegram tidak bisa menulis ke Saved Messages, jadi gudangnya chat bot pribadi ta' itu, tetap di akun Telegram Bos sendiri dan bisa dibuka dari HP lain.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding()
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 20))
    }

    func langkah(_ n: Int, _ teks: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(n)")
                .font(.caption.bold()).foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(biruTele, in: Circle())
            Text(teks).font(.subheadline)
        }
    }

    func ambilChatId() async {
        sibuk = true
        defer { sibuk = false }
        store.simpanPengaturan()
        do {
            let tele = Telegram(token: store.token)
            if let hasil = try await tele.chatIdDariUpdates() {
                store.chatId = String(hasil.id)
                store.simpanPengaturan()
                kabar = "Chat ID ketemu: \(hasil.id) (\(hasil.nama)). Tekan Simpan + Uji Koneksi."
            } else {
                kabar = "Belum ada pesan masuk ke bot. Kirim /start ke bot ta' di Telegram dulu, lalu coba lagi."
            }
        } catch {
            kabar = "Gagal: \(error.localizedDescription). Periksa token-nya Bos."
        }
    }

    func uji() async {
        sibuk = true
        defer { sibuk = false }
        store.simpanPengaturan()
        do {
            let tele = Telegram(token: store.token)
            let nama = try await tele.getMe()
            store.namaBot = nama
            UserDefaults.standard.set(nama, forKey: "namaBot")
            kabar = store.chatId.isEmpty
                ? "Bot @\(nama) hidup ✓. Tinggal isi Chat ID-nya Bos."
                : "Bot @\(nama) hidup dan siap ✓. Silakan unggah dari Beranda."
        } catch {
            kabar = "Gagal: \(error.localizedDescription). Periksa token-nya Bos."
        }
    }
}
