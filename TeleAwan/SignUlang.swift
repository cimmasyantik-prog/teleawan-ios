import Foundation
import SwiftUI
import UserNotifications

/// Pengingat sign ulang: aplikasi sideload (Sideloadly/AltStore) dengan
/// Apple ID gratis hanya berlaku 7 hari, sesudah itu aplikasi tidak bisa
/// dibuka sampai di-sign ulang. Tanggal sign terakhir dideteksi dari
/// tanggal ubah berkas aplikasi di bundel (berubah tiap pasang/sign ulang
/// menimpa, walau versi sama) dan disimpan; notifikasi lokal dijadwalkan
/// hari ke-5 dan ke-6. Ketuk notifikasi membuka tutorial sign ulang.
/// Batas jujur: sesudah kedaluwarsa aplikasi tidak bisa membuka dirinya
/// sendiri — sign ulang dari laptop, data tidak hilang.
enum PengingatSign {
    static let namaBukaTutorial = Notification.Name("ta.bukaTutorialSignUlang")
    private static let kunciTanggal = "ta.sign.tanggal"
    private static let kunciTahapTerakhir = "ta.sign.tahapTerakhir"
    static let masaBerlakuHari = 7

    static var tanggalSign: Date {
        let tersimpan = UserDefaults.standard.double(forKey: kunciTanggal)
        return tersimpan > 0 ? Date(timeIntervalSince1970: tersimpan) : Date()
    }
    static var tanggalHabis: Date {
        tanggalSign.addingTimeInterval(TimeInterval(masaBerlakuHari) * 86400)
    }
    /// Sisa hari penuh ke atas: hari terakhir tampil "1 hari" / "hari ini".
    static var sisaHari: Int {
        Int(ceil(tanggalHabis.timeIntervalSinceNow / 86400))
    }
    static var statusTeks: String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "id_ID")
        fmt.dateFormat = "EEEE, d MMMM yyyy HH.mm"
        let sisa = sisaHari
        if sisa > 1 {
            return "Sign terakhir: \(fmt.string(from: tanggalSign)). Berlaku sampai \(fmt.string(from: tanggalHabis)) — sisa \(sisa) hari. Pengingat muncul hari ke-5 dan ke-6."
        } else if sisa == 1 {
            return "Sign terakhir: \(fmt.string(from: tanggalSign)). Besok habis (\(fmt.string(from: tanggalHabis))) — sign ulang hari ini juga lewat Sideloadly."
        } else if tanggalHabis.timeIntervalSinceNow > 0 {
            return "Sign habis hari ini (\(fmt.string(from: tanggalHabis))) — sign ulang sekarang lewat Sideloadly sebelum aplikasinya terkunci."
        } else {
            return "Masa sign sudah lewat (\(fmt.string(from: tanggalHabis))). Sign ulang lewat Sideloadly, lalu ketuk \"Sudah Sign Ulang Hari Ini\"."
        }
    }

    /// Minta izin notifikasi lalu catat + jadwalkan. Dipanggil saat
    /// aplikasi dibuka; izin hanya diminta sekali oleh iOS.
    static func mintaIzinDanJadwalkan() {
        UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in
                DispatchQueue.main.async { catatDanJadwalkan() }
            }
    }

    /// Dipanggil tiap aplikasi dibuka/aktif: deteksi sign ulang dari
    /// tanggal ubah berkas bundel, lalu jadwalkan ulang pengingatnya.
    static func catatDanJadwalkan() {
        let sekarang = Date()
        var sign = tanggalSign
        if UserDefaults.standard.double(forKey: kunciTanggal) == 0 {
            sign = tanggalBerkasAplikasi() ?? sekarang
            simpan(sign)
        } else if let berkas = tanggalBerkasAplikasi(),
                  berkas.timeIntervalSince(sign) > 3600,
                  berkas.timeIntervalSinceNow < 3600 {
            // Berkas aplikasi lebih baru dari catatan: baru dipasang /
            // di-sign ulang menimpa — masa 7 hari mulai lagi dari situ.
            sign = berkas
            simpan(sign)
            UserDefaults.standard.removeObject(forKey: kunciTahapTerakhir)
        }
        jadwalkan(dari: sign)
    }

    /// Tombol manual sesudah sign ulang: masa 7 hari dihitung dari sekarang.
    static func tandaiSudahSignUlang() {
        simpan(Date())
        UserDefaults.standard.removeObject(forKey: kunciTahapTerakhir)
        jadwalkan(dari: Date())
    }

    private static func simpan(_ t: Date) {
        UserDefaults.standard.set(t.timeIntervalSince1970, forKey: kunciTanggal)
    }
    private static func tanggalBerkasAplikasi() -> Date? {
        let url = Bundle.main.executableURL ?? Bundle.main.bundleURL
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attrs?[.modificationDate] as? Date
    }

    private static func jadwalkan(dari sign: Date) {
        let pusat = UNUserNotificationCenter.current()
        pusat.removePendingNotificationRequests(withIdentifiers: ["ta.sign.hari5", "ta.sign.hari6"])
        let tahap: [(String, Int, String)] = [
            ("ta.sign.hari5", 5, "TeleAwan sisa 2 hari lagi — sign ulang lewat Sideloadly supaya tidak terkunci. Ketuk untuk tutorialnya."),
            ("ta.sign.hari6", 6, "TeleAwan besok habis masa sign-nya — sign ulang hari ini lewat Sideloadly. Ketuk untuk tutorialnya."),
        ]
        for (id, hari, isi) in tahap {
            let waktu = sign.addingTimeInterval(TimeInterval(hari) * 86400)
            let jeda = waktu.timeIntervalSinceNow
            let konten = UNMutableNotificationContent()
            konten.title = "Waktunya Sign Ulang TeleAwan"
            konten.body = isi
            konten.sound = .default
            konten.userInfo = ["signUlang": true]
            if let lampiran = lampiranIkonNotifikasi() {
                konten.attachments = [lampiran]
            }
            if jeda > 60 {
                let trigger = UNTimeIntervalNotificationTrigger(timeInterval: jeda, repeats: false)
                pusat.add(UNNotificationRequest(identifier: id, content: konten, trigger: trigger))
            } else if tanggalHabis.timeIntervalSinceNow > 0,
                      UserDefaults.standard.string(forKey: kunciTahapTerakhir) != id {
                // Sudah masuk hari ke-5/6 tapi jadwalnya terlewat (aplikasi
                // baru dibuka): ingatkan sebentar lagi, sekali per tahap.
                UserDefaults.standard.set(id, forKey: kunciTahapTerakhir)
                let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 60, repeats: false)
                pusat.add(UNNotificationRequest(identifier: id, content: konten, trigger: trigger))
            }
        }
    }
}

/// Delegate notifikasi: ketuk notifikasi sign ulang membuka tutorial;
/// banner tetap tampil walau aplikasi sedang di depan.
final class DelegateNotifikasi: NSObject, UNUserNotificationCenterDelegate {
    static let bersama = DelegateNotifikasi()
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if response.notification.request.content.userInfo["signUlang"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                NotificationCenter.default.post(name: PengingatSign.namaBukaTutorial, object: nil)
            }
        }
        completionHandler()
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound, .badge])
    }
}

/// Kartu status sign ulang: sisa hari + tombol tutorial + tandai selesai.
struct KartuSignUlang: View {
    @State private var tampilTutorial = false
    @State private var penyegar = 0
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "clock.badge.exclamationmark.fill")
                    .font(.title2)
                    .foregroundStyle(PengingatSign.sisaHari <= 2 ? .yellow : biruTele)
                Text("Sign Ulang (7 Hari)").font(.headline)
                Spacer()
                Text(PengingatSign.sisaHari > 0 ? "Sisa \(PengingatSign.sisaHari) hari" : "Habis")
                    .font(.caption.bold())
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background((PengingatSign.sisaHari <= 2 ? Color.yellow : biruTele).opacity(0.25),
                                in: Capsule())
            }
            Text(PengingatSign.statusTeks)
                .font(.caption).foregroundStyle(.secondary)
                .id(penyegar)
            HStack(spacing: 12) {
                Button {
                    tampilTutorial = true
                } label: {
                    Label("Tutorial Sign Ulang", systemImage: "list.number")
                        .frame(maxWidth: .infinity).padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent).tint(biruTele)
                Button("Sudah Sign Ulang Hari Ini") {
                    PengingatSign.tandaiSudahSignUlang()
                    penyegar += 1
                }
                .buttonStyle(.bordered)
            }
            .font(.caption.bold())
        }
        .padding()
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 20))
        .sheet(isPresented: $tampilTutorial) { TutorialSignView() }
    }
}

/// Tutorial sign ulang Sideloadly langkah demi langkah, dibuka dari
/// notifikasi pengingat atau kartu Sign Ulang di tab Atur.
struct TutorialSignView: View {
    @Environment(\.dismiss) private var tutup
    private let langkah: [(String, String)] = [
        ("Siapkan laptop dan kabel", "Pakai laptop Windows yang biasa dipakai memasang TeleAwan. Colok iPhone ke laptop pakai kabel data, ketuk Percaya bila iPhone bertanya."),
        ("Pastikan iTunes dan iCloud terpasang", "Keduanya dari situs Apple langsung, bukan Microsoft Store. Kalau kemarin sudah bisa memasang, lewati langkah ini."),
        ("Ambil .ipa TeleAwan terbaru", "Pakai berkas .ipa TeleAwan terakhir yang dikirim, simpan di laptop."),
        ("Buka Sideloadly di laptop", "Seret berkas .ipa TeleAwan ke jendela Sideloadly, atau ketuk ikon .ipa lalu pilih berkasnya. Pastikan nama iPhone ta' yang terpilih di kolom perangkat."),
        ("Isi Apple ID yang sama", "Tulis Apple ID yang sama dengan pemasangan sebelumnya, lalu ketuk Start. Kata sandi dan kode verifikasi dimasukkan di laptop saja, jangan kirim ke siapa pun."),
        ("Tunggu sampai selesai", "Sideloadly memasang menimpa aplikasi lama. Jangan hapus TeleAwan lama dan jangan cabut kabel sebelum tulisan Done muncul — token bot dan daftar file tetap aman karena ditimpa, bukan dihapus."),
        ("Buka TeleAwan di iPhone", "Kalau diminta percaya pengembang: Pengaturan > Umum > VPN & Manajemen Perangkat > ketuk Apple ID ta' > Percaya. Mode Pengembang tetap menyala di Pengaturan > Privasi & Keamanan."),
        ("Tandai selesai", "Di TeleAwan buka tab Atur > Sign Ulang > Sudah Sign Ulang Hari Ini. Masa berlaku mulai lagi 7 hari, pengingat berikutnya muncul hari ke-5 dan ke-6."),
    ]
    var body: some View {
        NavigationStack {
            ZStack {
                gradasi.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 12) {
                                Image("LogoTeleAwan")
                                    .resizable().scaledToFit()
                                    .frame(width: 52, height: 52)
                                    .clipShape(RoundedRectangle(cornerRadius: 13))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Sisa masa sign").font(.headline)
                                    Text(PengingatSign.sisaHari > 0
                                         ? "Sisa \(PengingatSign.sisaHari) hari lagi"
                                         : "Sudah habis")
                                        .font(.subheadline.bold()).foregroundStyle(biruTele)
                                }
                            }
                            Text(PengingatSign.statusTeks)
                                .font(.subheadline).foregroundStyle(.white.opacity(0.85))
                            Text("Apple ID gratis membuat aplikasi sideload hanya berlaku 7 hari. Sign ulang sebelum habis supaya TeleAwan tidak terkunci; sesudah habis pun file di Telegram dan data aplikasi tidak hilang, tinggal sign ulang lalu buka lagi.")
                                .font(.caption).foregroundStyle(.white.opacity(0.6))
                        }
                        .padding()
                        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 20))
                        ForEach(Array(langkah.enumerated()), id: \.offset) { i, l in
                            HStack(alignment: .top, spacing: 12) {
                                Text("\(i + 1)")
                                    .font(.headline.bold()).foregroundStyle(.white)
                                    .frame(width: 32, height: 32)
                                    .background(biruTele, in: Circle())
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(l.0).font(.subheadline.bold())
                                    Text(l.1).font(.caption).foregroundStyle(.white.opacity(0.75))
                                }
                                Spacer()
                            }
                            .padding()
                            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 20))
                        }
                        Button("Sudah Sign Ulang Hari Ini") {
                            PengingatSign.tandaiSudahSignUlang()
                            tutup()
                        }
                        .buttonStyle(.borderedProminent).tint(biruTele)
                        .frame(maxWidth: .infinity)
                    }
                    .padding()
                }
            }
            .navigationTitle("Tutorial Sign Ulang")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Tutup") { tutup() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
