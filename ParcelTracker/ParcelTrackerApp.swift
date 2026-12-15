import SwiftUI

@main
struct ParcelTrackerApp: App {
    @StateObject private var store = ParcelStore()
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .environment(\.layoutDirection, .rightToLeft)
                .tint(.teal)
        }
    }
}

enum Carrier: String, Codable, CaseIterable {
    case cainiao = "Cainiao / AliExpress"
    case algeriePoste = "Algérie Poste"
    case dhd = "DHD Delivery"
    case ems = "EMS"
    case other = "ناقل آخر"

    var icon: String {
        switch self {
        case .cainiao: return "shippingbox.fill"
        case .algeriePoste: return "envelope.fill"
        case .dhd: return "truck.box.fill"
        case .ems: return "bolt.fill"
        case .other: return "cube.box.fill"
        }
    }

    func trackingURL(code: String) -> URL {
        let encoded = code.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? code
        switch self {
        case .cainiao:
            return URL(string: "https://global.cainiao.com/detail.htm?mailNoList=\(encoded)")!
        case .algeriePoste:
            return URL(string: "https://www.poste.dz/")!
        case .dhd:
            return URL(string: "https://dhd-dz.com/")!
        case .ems:
            return URL(string: "https://www.ems.post/en/global-network/tracking")!
        case .other:
            return URL(string: "https://www.17track.net/en/track#nums=\(encoded)")!
        }
    }

    static func detect(code raw: String) -> Carrier {
        let code = raw.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        if code.hasPrefix("DHD") { return .dhd }
        if code.hasPrefix("CNG") || code.hasPrefix("LP") || code.hasPrefix("YT") || code.hasPrefix("SY") {
            return .cainiao
        }
        // UPU S10: 2 letters + 9 digits + 2-letter country code
        let isS10 = code.count == 13
            && code.prefix(2).allSatisfy(\.isLetter)
            && code.dropFirst(2).prefix(9).allSatisfy(\.isNumber)
            && code.suffix(2).allSatisfy(\.isLetter)
        if isS10 {
            if code.hasPrefix("E") { return .ems }
            if code.hasSuffix("DZ") { return .algeriePoste }
            // AliExpress/Cainiao packets routed via UAE etc.
            return .cainiao
        }
        if code.allSatisfy(\.isNumber) && code.count >= 8 { return .dhd }
        return .other
    }
}

struct Parcel: Identifiable, Codable, Equatable {
    var id = UUID()
    var code: String
    var carrier: Carrier
    var destination: String = ""
    var note: String = ""
    var stage: Int = 0          // 0...6
    var lastEvent: String = "تمت إضافة الطرد — افتح التتبع الرسمي لآخر تحديث"
    var lastEventDate: Date = Date()
    var archived: Bool = false
    var addedAt: Date = Date()

    static let stages = ["تم الشحن", "في الطريق", "غادر بلد الإرسال", "وصل الجزائر", "الجمارك والفرز", "قيد التوصيل", "تم التسليم"]
}

@MainActor
final class ParcelStore: ObservableObject {
    @Published var parcels: [Parcel] = [] { didSet { save() } }
    private let key = "parcels.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([Parcel].self, from: data) {
            parcels = decoded
        } else {
            var seed = Parcel(code: "LA227498593AE", carrier: .cainiao,
                              destination: "جيجل",
                              note: "رقم ثانوي: CNG00100339448080 — التقدير: 23 ديسمبر 2026 إلى 7 جانفي 2027",
                              stage: 2,
                              lastEvent: "في الطريق نحو المطار — مغادرة الصين",
                              lastEventDate: Self.date(2026, 12, 14))
            seed.addedAt = Self.date(2026, 12, 15)
            parcels = [seed]
        }
    }

    private static func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        Calendar(identifier: .gregorian).date(from: DateComponents(year: y, month: m, day: d)) ?? Date()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(parcels) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    @discardableResult
    func add(code raw: String) -> Parcel? {
        let code = raw.uppercased().filter { !$0.isWhitespace }
        guard !code.isEmpty else { return nil }
        if let existing = parcels.first(where: { $0.code == code }) { return existing }
        let parcel = Parcel(code: code, carrier: Carrier.detect(code: code))
        parcels.insert(parcel, at: 0)
        return parcel
    }

    func update(_ parcel: Parcel) {
        if let i = parcels.firstIndex(where: { $0.id == parcel.id }) { parcels[i] = parcel }
    }

    func delete(_ parcel: Parcel) { parcels.removeAll { $0.id == parcel.id } }
}

struct ContentView: View {
    @EnvironmentObject var store: ParcelStore
    @State private var newCode = ""
    @State private var showArchived = false
    @State private var search = ""

    private var visible: [Parcel] {
        store.parcels.filter { p in
            p.archived == showArchived &&
            (search.isEmpty || p.code.localizedCaseInsensitiveContains(search)
             || p.carrier.rawValue.localizedCaseInsensitiveContains(search))
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "barcode.viewfinder").foregroundStyle(.teal)
                        TextField("أدخل كود التتبع فقط", text: $newCode)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .submitLabel(.go)
                            .onSubmit(addParcel)
                        Button("تتبع", action: addParcel)
                            .buttonStyle(.borderedProminent)
                            .disabled(newCode.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    .padding(.vertical, 4)
                    if !newCode.trimmingCharacters(in: .whitespaces).isEmpty {
                        Label("الناقل المكتشف: \(Carrier.detect(code: newCode).rawValue)",
                              systemImage: Carrier.detect(code: newCode).icon)
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } header: {
                    Text("طرد جديد")
                } footer: {
                    Text("يكفي إدخال الكود — يُكتشف الناقل تلقائياً من صيغة الرقم.")
                }

                Section(showArchived ? "المؤرشفة" : "طرودي") {
                    if visible.isEmpty {
                        ContentUnavailableView(showArchived ? "لا طرود مؤرشفة" : "لا طرود بعد",
                                               systemImage: "shippingbox",
                                               description: Text("أدخل كود تتبع في الأعلى للبدء."))
                    }
                    ForEach(visible) { parcel in
                        NavigationLink(value: parcel.id) { ParcelRow(parcel: parcel) }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) { store.delete(parcel) } label: {
                                    Label("حذف", systemImage: "trash")
                                }
                                Button {
                                    var p = parcel; p.archived.toggle(); store.update(p)
                                } label: {
                                    Label(parcel.archived ? "استعادة" : "أرشفة",
                                          systemImage: parcel.archived ? "arrow.uturn.backward" : "archivebox")
                                }.tint(.orange)
                            }
                    }
                }
            }
            .navigationTitle("تتبع الطرود 📦")
            .searchable(text: $search, prompt: "بحث برقم التتبع أو الناقل")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showArchived.toggle()
                    } label: {
                        Label(showArchived ? "النشطة" : "المؤرشفة",
                              systemImage: showArchived ? "shippingbox" : "archivebox")
                    }
                }
            }
            .navigationDestination(for: UUID.self) { id in
                if let parcel = store.parcels.first(where: { $0.id == id }) {
                    ParcelDetail(parcel: parcel)
                }
            }
        }
    }

    private func addParcel() {
        if store.add(code: newCode) != nil { newCode = "" }
    }
}

struct ParcelRow: View {
    let parcel: Parcel
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: parcel.carrier.icon).foregroundStyle(.teal)
                Text(parcel.code).font(.headline).monospaced()
                Spacer()
                Text(Parcel.stages[min(parcel.stage, 6)])
                    .font(.caption.bold())
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Color.teal.opacity(0.15), in: Capsule())
                    .foregroundStyle(.teal)
            }
            Text(parcel.lastEvent).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            ProgressView(value: Double(parcel.stage), total: 6).tint(.teal)
            HStack {
                Text(parcel.carrier.rawValue)
                if !parcel.destination.isEmpty { Text("• \(parcel.destination)") }
                Spacer()
                Text(parcel.lastEventDate, style: .date)
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}

struct ParcelDetail: View {
    @EnvironmentObject var store: ParcelStore
    @State var parcel: Parcel
    @Environment(\.openURL) private var openURL

    var body: some View {
        Form {
            Section {
                LabeledContent("الكود", value: parcel.code).monospaced()
                LabeledContent("الناقل", value: parcel.carrier.rawValue)
                Button {
                    UIPasteboard.general.string = parcel.code
                } label: { Label("نسخ الكود", systemImage: "doc.on.doc") }
                Button {
                    openURL(parcel.carrier.trackingURL(code: parcel.code))
                } label: { Label("فتح التتبع الرسمي عند الناقل", systemImage: "safari") }
                    .font(.headline)
            } header: { Text("الطرد") } footer: {
                Text("الحالة المعروضة هنا آخر ما سجّلته بنفسك — التحديث الحي عند الناقل الرسمي.")
            }

            Section("المراحل") {
                ForEach(Array(Parcel.stages.enumerated()), id: \.offset) { index, stage in
                    HStack {
                        Image(systemName: index < parcel.stage ? "checkmark.circle.fill"
                              : index == parcel.stage ? "location.circle.fill" : "circle")
                            .foregroundStyle(index <= parcel.stage ? Color.teal : Color.secondary)
                        Text(stage)
                            .fontWeight(index == parcel.stage ? .bold : .regular)
                            .foregroundStyle(index <= parcel.stage ? .primary : .secondary)
                        Spacer()
                        if index == parcel.stage {
                            Text(parcel.lastEventDate, style: .date)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Stepper("تقديم المرحلة يدوياً", value: $parcel.stage, in: 0...6)
                    .onChange(of: parcel.stage) { _, _ in
                        parcel.lastEventDate = Date()
                        store.update(parcel)
                    }
            }

            Section("آخر حدث") {
                TextField("وصف آخر حدث", text: $parcel.lastEvent, axis: .vertical)
                    .onSubmit { store.update(parcel) }
                DatePicker("تاريخه", selection: $parcel.lastEventDate, displayedComponents: .date)
                    .onChange(of: parcel.lastEventDate) { _, _ in store.update(parcel) }
            }

            Section("تفاصيل اختيارية") {
                TextField("الوجهة (مثال: جيجل)", text: $parcel.destination)
                    .onSubmit { store.update(parcel) }
                TextField("ملاحظة", text: $parcel.note, axis: .vertical)
                    .onSubmit { store.update(parcel) }
                Picker("الناقل", selection: $parcel.carrier) {
                    ForEach(Carrier.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .onChange(of: parcel.carrier) { _, _ in store.update(parcel) }
            }

            Section {
                Button(parcel.archived ? "استعادة من الأرشيف" : "أرشفة الطرد") {
                    parcel.archived.toggle(); store.update(parcel)
                }
                Button("حذف الطرد", role: .destructive) { store.delete(parcel) }
            }
        }
        .navigationTitle(parcel.code)
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { store.update(parcel) }
    }
}
