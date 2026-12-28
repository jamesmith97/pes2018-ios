// Changed from Touchline 23 (MIT, github.com/ohxiaoguang/touchline23): the owner's Thai launcher in place of the settings form.
// The scan, the settings and the hand-over to the host are Touchline 23's.
//
// Launcher: the settings screen shown before the game starts (front_ios.m dm_show_launcher). Its settings come from the app's dm/launcher.json, which build_ipa.sh writes for this game
// from dm/games/settings.tsv (dm/games/settings.py): each sets an environment variable the host reads when the game starts. A variable an env file set (Documents/env.txt, the bundle's
// dm/env.txt; main.m lists them in DM_ENV_FILE_KEYS) is shown but kept. The choices are kept in UserDefaults. DM_LAUNCHER=0 in Documents/env.txt starts the game at once, as an app
// without launcher.json does.
//
// Game files: the App's own Documents is the scan root, searched at every depth by the shared module (dm/apple/ResourceDiscovery.swift, the same code the Mac launcher runs). The
// player drops the files in through the Files app - no picker, no copy - and the launcher shows what was identified and checks it against this App's prepared modules before Play.
import SwiftUI
import UIKit
import os
import Photos

private let defaults = UserDefaults.standard

/// The title this App was packed for: main.m sets it from the game profile (DM_GAME_ID) during
/// boot; Info.plist's NXTitleID is the fallback, as on the Mac.
private var titleID: UInt64 {
    if let text = ProcessInfo.processInfo.environment["DM_TITLE_ID"], let value = UInt64(text, radix: 16) { return value }
    return UInt64(Bundle.main.object(forInfoDictionaryKey: "NXTitleID") as? String ?? "", radix: 16) ?? 0
}

private var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

/// Scan, verify and hand the result to the host. Everything expensive runs off the main thread.
private final class ResourceScan: ObservableObject {
    @Published var busy = false
    @Published var message = "Looking for this game's files…"
    @Published var report: DiscoveryReport?
    @Published var chosen: ResourceCombination?
    @Published var checked = false
    private var revision = 0
    private var modules: [ModuleBuild] { ResourceDiscovery.preparedBuilds(bundle: .main) }
    var ready: Bool { checked && chosen != nil }
    var external: Bool { ProcessInfo.processInfo.environment["DM_RESOURCE_BACKEND"] == "nsp" }

    /// `note` replaces the report's own message (used after Play finds a changed file).
    func rescan(note: String? = nil) {
        revision += 1; let token = revision
        busy = true; checked = false; chosen = nil; report = nil; message = note ?? "Looking for this game's files…"
        let root = documents, title = titleID, modules = self.modules
        DispatchQueue.global(qos: .userInitiated).async {
            let report = ResourceDiscovery.scan(root: root, titleID: title, modules: modules)
            DispatchQueue.main.async {
                guard token == self.revision else { return }
                self.busy = false
                self.report = report
                self.message = note ?? report.message
                guard report.ready else { self.chosen = nil; return }
                report.applyEnvironment()
                report.excludeResourcesFromBackup()
                self.chosen = report.selection
                self.checked = true
            }
        }
    }

    /// A conflict, or an update this App cannot use: the player decides here.
    func choose(_ combination: ResourceCombination) {
        chosen = combination
        checked = true
        report = report?.selecting(combination)
        _ = report?.applyEnvironment()
        message = "Using " + combination.summary + "."
        fputs("launcher: using \(combination.summary)\n", stderr)
    }

    /// Read the selection once more before the game mounts: a file that changed or a
    /// drive that went away is reported here, not inside the game.
    func verify(_ play: @escaping () -> Void) {
        guard let chosen, let report else { return }
        busy = true; message = "Checking the selected files…"
        let modules = self.modules, title = report.titleID
        DispatchQueue.global(qos: .userInitiated).async {
            let problem = ResourceDiscovery.verify(base: chosen.base, update: chosen.update,
                                                   keys: chosen.keys, titleID: title, modules: modules)
                ?? ResourceDiscovery.verifyAddons(chosen, titleID: title)
            DispatchQueue.main.async {
                self.busy = false
                if let problem { self.checked = false; self.message = problem; return }
                self.report?.selecting(chosen).applyEnvironment()
                self.checked = true
                play()
            }
        }
    }

    /// The path as the player sees it in the Files app (Documents is "On My iPhone → <App>").
    func shown(_ file: ResourceFile?) -> String {
        guard let file else { return "Not found" }
        let relative = file.path.hasPrefix(documents.path) ? String(file.path.dropFirst(documents.path.count)) : file.path
        return file.detail + " · " + (relative.hasPrefix("/") ? String(relative.dropFirst()) : relative)
    }
}

private func info(_ key: String) -> Any? { Bundle.main.object(forInfoDictionaryKey: key) }

/// The embedded-mode answer, computed once (a file-scope `let` initializes lazily) and logged so a player's log.txt
/// says which of the host's roots was used or what was missing. See BundledResources for why the roots are the host's.
private let bundledProblem: String? = {
    let problem = BundledResources.problem(environment: ProcessInfo.processInfo.environment,
                                           documents: documents.path,
                                           bundle: Bundle.main.resourcePath ?? "")
    fputs("launcher: embedded resources: \(problem ?? "ok")\n", stderr)
    return problem
}()

// MARK: - Look

private enum Look {
    static let text = Color(red: 0.97, green: 0.973, blue: 1)
    static let soft = Color(red: 0.867, green: 0.886, blue: 1)
    static let dim = Color(red: 0.725, green: 0.757, blue: 1)
    static let navy = Color(red: 0.043, green: 0.039, blue: 0.29)
    static let mint = Color(red: 0.239, green: 0.969, blue: 0.706)
    static let toggle = Color(red: 0.07, green: 0.79, blue: 0.54)
    static let pink = Color(red: 1, green: 0.76, blue: 0.925)
    static let glass = Color(red: 0.047, green: 0.043, blue: 0.275).opacity(0.80)
    static let row = Color.white.opacity(0.08)
    static let line = Color.white.opacity(0.13)
}

private let contactPage = URL(string: "https://www.facebook.com/share/1QceqqpiMt/")!
private let supportQR = URL(string: "https://github.com/jamesmith97/pes2018-ios/releases/download/Patch-thai/donate-qr.jpg")!

/// Thai words on the touch buttons (DmGamepad.m reads DM_PAD_LABELS).
private let padLabels = Setting(env: "DM_PAD_LABELS", kind: "toggle", label: "Thai button names", note: "", def: "1",
                                options: nil, min: nil, max: nil, step: nil, section: "Controls")

private let settingNames: [String: String] = [
    "DM_FPS_TARGET": "อัตราเฟรม", "DM_RENDER_SCALE": "ความละเอียดภาพ", "DM_OPMODE": "โหมดเครื่อง",
    "DM_PRESENT_UPSCALE": "เพิ่มความคมภาพ", "DM_LANG": "ภาษาในเกม", "DM_PICTURE_FIT": "ขนาดภาพ",
    "DM_SHOW_FPS": "แสดงตัวเลขเฟรมเรต", "DM_TOUCH_HAPTICS": "สั่นเมื่อแตะปุ่ม", "DM_RUMBLE": "สั่นตามเกม",
    "DM_RUMBLE_GAIN": "ความแรงการสั่น", "DM_FPS_HOLD": "คุมจังหวะภาพเมื่อเฟรมมาช้า",
    "DM_METAL_HUD": "แสดงข้อมูลประสิทธิภาพ", "DM_TOUCH_INPUT": "ให้เกมรับการแตะหน้าจอ",
    "DM_TOUCH_CONTROLS": "แสดงปุ่มบนจอ", "DM_RIGHT_STICK_VISIBLE": "แสดงสติ๊กขวาในโหมด 3D",
    "DM_PAD_LABELS": "คำแปลไทยบนปุ่ม",
]
private let optionNames: [String: String] = [
    "Game default": "ตามเกม", "30 fps": "30", "60 fps": "60", "Docked": "ต่อทีวี", "Handheld": "พกพา",
    "Standard": "ปกติ", "Fit": "พอดีจอ", "Fill": "เต็มจอ",
]
private let groupNames = ["Game": "ภาพและเกม", "Controls": "การควบคุม", "Performance": "ประสิทธิภาพ"]

private enum Page: String { case play, files, set, donate, about }

// MARK: - Settings

private struct ThaiSettingRow: View {
    let s: Setting
    @ObservedObject var m: LauncherModel
    private var value: String { m.values[s.env] ?? s.def }

    var body: some View {
        let locked = m.fromFile.contains(s.env)
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(settingNames[s.env] ?? s.label)
                if locked { Text("กำหนดไว้ในไฟล์ env.txt").font(.caption).foregroundStyle(Look.dim) }
            }
            Spacer(minLength: 8)
            control
        }
        .frame(minHeight: 50)
        .disabled(locked || (s.env == "DM_RIGHT_STICK_VISIBLE" && !m.rightStickSettingEnabled))
    }

    @ViewBuilder private var control: some View {
        let name = settingNames[s.env] ?? s.label
        switch s.kind {
        case "choice":
            let options = s.options ?? []
            if options.count <= 3 { segments(options, name) } else {
                Menu {
                    Picker(name, selection: m.binding(s)) { ForEach(options, id: \.[0]) { Text(title($0)).tag($0[0]) } }
                } label: {
                    HStack(spacing: 8) {
                        Text(options.first { $0[0] == value }.map(title) ?? value).lineLimit(1).fixedSize()
                        Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.semibold))
                    }
                    .font(.subheadline.weight(.medium)).foregroundStyle(Look.text)
                    .padding(.horizontal, 14).frame(minHeight: 36).background(Color.white.opacity(0.16), in: .capsule).contentShape(.capsule)
                }
                .buttonStyle(.plain).accessibilityLabel(name)
            }
        case "range":
            let number = Binding<Double>(get: { Double(value) ?? 1 }, set: { m.set(s, String(format: "%.2f", $0)) })
            HStack(spacing: 10) {
                Slider(value: number, in: (s.min ?? 0)...(s.max ?? 1), step: s.step ?? 0.05).frame(maxWidth: 150).tint(Look.toggle)
                    .accessibilityLabel(name)
                Text("\(Int((number.wrappedValue * 100).rounded()))%").monospacedDigit().foregroundStyle(Look.soft).frame(width: 50, alignment: .trailing)
            }
        default:
            Toggle(name, isOn: Binding(get: { value == s.onValue }, set: { m.set(s, $0 ? s.onValue : s.offValue) }))
                .labelsHidden().tint(Look.toggle)
        }
    }

    private func title(_ option: [String]) -> String { optionNames[option[1]] ?? option[1] }

    private func segments(_ options: [[String]], _ name: String) -> some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.[0]) { option in
                let on = value == option[0]
                Button { m.set(s, option[0]) } label: {
                    Text(title(option)).font(.subheadline.weight(.medium)).lineLimit(1).fixedSize()
                        .padding(.horizontal, 14).frame(minWidth: 52, minHeight: 36)
                        .foregroundStyle(on ? Look.navy : Look.text)
                        .background(on ? Look.text : .clear, in: .capsule)
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(name) \(title(option))").accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(2).background(Color.white.opacity(0.12), in: .capsule)
    }
}

// MARK: - The support QR

/// The owner's PromptPay picture, the same address as the PES 2018 launcher's: it is not in the app, so it can be changed without a new build.
private final class SupportPicture: ObservableObject {
    @Published var image: UIImage?
    @Published var failed = false
    @Published var saved: String?

    func load() {
        guard image == nil else { return }
        failed = false
        URLSession.shared.dataTask(with: supportQR) { data, _, _ in
            let picture = data.flatMap(UIImage.init(data:))
            DispatchQueue.main.async { self.image = picture; self.failed = picture == nil }
        }.resume()
    }

    func save() {
        guard let image else { return }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async { self.saved = "ยังไม่ได้อนุญาตรูปภาพ" }
                return
            }
            PHPhotoLibrary.shared().performChanges({ PHAssetChangeRequest.creationRequestForAsset(from: image) }) { ok, _ in
                DispatchQueue.main.async { self.saved = ok ? "บันทึกแล้ว" : "บันทึกไม่ได้" }
            }
        }
    }
}

// MARK: - The launcher

private struct LauncherView: View {
    @ObservedObject var m: LauncherModel
    let play: () -> Void
    @State private var memory = os_proc_available_memory()
    @State private var page = Page(rawValue: ProcessInfo.processInfo.environment["DM_LAUNCHER_PAGE"] ?? "") ?? .play
    @StateObject private var resources = ResourceScan()
    @StateObject private var picture = SupportPicture()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var ready: Bool { resources.external ? resources.ready : bundledProblem == nil }

    var body: some View {
        GeometryReader { g in
            let phone = g.size.height < 600
            ZStack(alignment: .topLeading) {
                ball(g.size, phone)
                    .blur(radius: page == .play ? 0 : phone ? 14 : 22)   // an open page puts the picture out of focus
                    .brightness(page == .play ? 0 : -0.12)
                    .scaleEffect(page == .play || reduceMotion ? 1 : 1.05)
                    .animation(.easeOut(duration: 0.35), value: page)
                left(phone)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(.leading, phone ? 4 : 56).padding(.bottom, phone ? 10 : 48)
                if page != .play {
                    panel(phone)
                        .frame(width: min(phone ? 440 : 540, g.size.width * 0.52))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .padding(.top, phone ? 70 : 104).padding(.bottom, phone ? 4 : 40).padding(.trailing, phone ? 0 : 40)
                        .transition(.opacity)
                }
                tabs(phone)
                    .frame(maxWidth: .infinity, alignment: phone ? .trailing : .center)
                    .padding(.top, phone ? 12 : 28)
                if !phone {
                    Button { show(.about) } label: { Image(systemName: "info").font(.title3.weight(.medium)).frame(width: 52, height: 52).contentShape(.circle) }
                        .buttonStyle(.plain).glassEffect(.regular.tint(Look.glass).interactive(), in: .circle)
                        .accessibilityLabel("เกี่ยวกับแอป")
                        .frame(maxWidth: .infinity, alignment: .trailing).padding(.top, 28).padding(.trailing, 40)
                }
            }
        }
        .background { ground.ignoresSafeArea() }
        .foregroundStyle(Look.text)
        .environment(\.locale, Locale(identifier: "th"))
        .preferredColorScheme(.dark)
        .task {
            if resources.external { resources.rescan() }
            while !Task.isCancelled {
                memory = os_proc_available_memory()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func show(_ next: Page) { withAnimation(.easeOut(duration: 0.18)) { page = page == next ? .play : next } }

    // MARK: background

    private var ground: some View {
        GeometryReader { g in
            let w = g.size.width
            ZStack {
                RadialGradient(stops: [.init(color: Color(red: 0.29, green: 0.36, blue: 1), location: 0),
                                       .init(color: Color(red: 0.173, green: 0.157, blue: 0.81), location: 0.36),
                                       .init(color: Color(red: 0.078, green: 0.059, blue: 0.47), location: 0.72),
                                       .init(color: Color(red: 0.047, green: 0.035, blue: 0.314), location: 1)],
                               center: UnitPoint(x: 0.76, y: 0.40), startRadius: 0, endRadius: w * 0.95)
                RadialGradient(colors: [Color(red: 1, green: 0.16, blue: 0.67).opacity(0.85), .clear],
                               center: UnitPoint(x: 1.04, y: 1.04), startRadius: 0, endRadius: w * 0.5)
            }
        }
    }

    private static func picture(_ name: String) -> UIImage? { Bundle.main.path(forResource: name, ofType: "webp").flatMap(UIImage.init(contentsOfFile:)) }
    private static let ballPicture = picture("fifa23-ball"), titlePicture = picture("fifa23-title")

    @ViewBuilder private func ball(_ size: CGSize, _ phone: Bool) -> some View {
        if let image = Self.ballPicture {
            let side = size.height * (phone ? 1.16 : 1.10)
            Image(uiImage: image).resizable().frame(width: side, height: side)
                .shadow(color: Color(red: 0.016, green: 0.012, blue: 0.157).opacity(0.55), radius: 28, x: -18, y: 26)
                .position(x: size.width * (phone ? 0.74 : 0.84), y: size.height * (phone ? 0.52 : 0.60))
                .accessibilityHidden(true)
        }
    }

    // MARK: the left column

    private func left(_ phone: Bool) -> some View {
        VStack(alignment: .leading, spacing: phone ? 12 : 22) {
            if let title = Self.titlePicture {
                Image(uiImage: title).resizable().scaledToFit().frame(width: phone ? 340 : 470)
                    .shadow(color: Look.navy.opacity(0.45), radius: 14, y: 10)
                    .accessibilityLabel("FIFA 23 Legacy Edition").accessibilityAddTraits(.isHeader)
            }
            Text(status).font(.system(size: phone ? 16 : 20)).foregroundStyle(Look.soft)
            Button {
                if !ready { withAnimation(.easeOut(duration: 0.18)) { page = .files } }
                else if resources.external { resources.verify(play) } else { play() }
            } label: {
                HStack(spacing: 12) {
                    if resources.busy { ProgressView().tint(Look.navy) } else if ready { Image(systemName: "play.fill") }
                    Text(resources.busy ? "กำลังตรวจไฟล์…" : ready ? "เล่นเกม" : "เพิ่มไฟล์เกม")
                }
                .font(.system(size: phone ? 21 : 26, weight: .semibold)).foregroundStyle(Look.navy)
                .frame(width: phone ? 260 : 340, height: phone ? 58 : 76)
                .background(Look.mint, in: .capsule).contentShape(.capsule)
                .shadow(color: Look.navy.opacity(0.5), radius: 20, y: 12)
            }
            .buttonStyle(.plain).disabled(resources.busy)
            HStack(spacing: 10) {
                Button { show(.donate) } label: { pill("สนับสนุน", "heart", phone) }.buttonStyle(.plain)
                Link(destination: contactPage) { pill("ติดต่อสอบถาม", "message", phone) }.buttonStyle(.plain)
            }
            Button { show(.about) } label: {
                Text("FIFA 23 Launcher · by JPCPhone").font(.footnote).foregroundStyle(Look.dim).contentShape(.rect)
            }.buttonStyle(.plain)
        }
    }

    private func pill(_ title: String, _ symbol: String, _ phone: Bool) -> some View {
        Label(title, systemImage: symbol).font(.system(size: phone ? 15 : 17, weight: .medium)).lineLimit(1).fixedSize()
            .padding(.horizontal, phone ? 16 : 22).frame(height: phone ? 44 : 52).contentShape(.capsule)
            .glassEffect(.regular.interactive(), in: .capsule)
    }

    private var status: String {
        let ram = String(format: "แรมที่ใช้ได้ %.1f GB", Double(memory) / 1_073_741_824)
        if resources.busy { return "กำลังตรวจไฟล์เกม" }
        return ready ? "ไฟล์เกมพร้อม · " + ram : resources.external ? "วางไฟล์เกมก่อนเริ่มเล่น · " + ram : "ไฟล์ในแอปไม่ครบ"
    }

    // MARK: tabs

    private func tabs(_ phone: Bool) -> some View {
        HStack(spacing: 2) {
            tab(.play, "เล่น", "soccerball", phone); tab(.files, "ไฟล์เกม", "folder", phone); tab(.set, "ตั้งค่า", "slider.horizontal.3", phone)
        }
        .padding(4).glassEffect(.regular.tint(Look.glass), in: .capsule)
    }

    private func tab(_ to: Page, _ title: String, _ symbol: String, _ phone: Bool) -> some View {
        let on = page == to
        return Button { withAnimation(.easeOut(duration: 0.18)) { page = to } } label: {
            Label(title, systemImage: symbol).font(.system(size: phone ? 15 : 16, weight: .medium)).lineLimit(1).fixedSize()
                .padding(.horizontal, phone ? 16 : 20).frame(height: 44)
                .foregroundStyle(on ? Look.navy : Look.text).background(on ? Look.text : .clear, in: .capsule).contentShape(.capsule)
        }
        .buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
    }

    // MARK: panels

    private func panel(_ phone: Bool) -> some View {
        ViewThatFits(in: .vertical) {
            content(phone)
            ScrollView { content(phone) }.scrollIndicators(.hidden)
        }
        .clipShape(.rect(cornerRadius: phone ? 30 : 38))
        .glassEffect(.regular.tint(Look.glass), in: .rect(cornerRadius: phone ? 30 : 38))
    }

    private func content(_ phone: Bool) -> some View {
        VStack(alignment: .leading, spacing: phone ? 10 : 14) {
            switch page {
            case .files: files(phone)
            case .set: settings(phone)
            case .donate: donate(phone)
            case .about: about(phone)
            case .play: EmptyView()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(phone ? 16 : 26)
    }

    private func heading(_ title: String, _ phone: Bool) -> some View {
        Text(title).font(.system(size: phone ? 20 : 28, weight: .semibold)).accessibilityAddTraits(.isHeader)
    }

    private func box<C: View>(_ phone: Bool, @ViewBuilder _ rows: () -> C) -> some View {
        VStack(spacing: 0, content: rows).padding(.horizontal, phone ? 16 : 20).background(Look.row, in: .rect(cornerRadius: phone ? 20 : 24))
    }
    private var line: some View { Look.line.frame(height: 1) }

    private struct Group: Identifiable { let id: String; var rows: [Setting] }
    private var groups: [Group] {
        var out = ["Game", "Controls", "Performance"].map { Group(id: $0, rows: []) }
        for s in m.settings where m.shown(s) {
            let i = out.firstIndex { $0.id == (s.section ?? "Controls") } ?? 0
            out[i].rows.append(s)
        }
        return out.filter { !$0.rows.isEmpty }
    }

    @ViewBuilder private func settings(_ phone: Bool) -> some View {
        if !phone { heading("ตั้งค่า", phone) }   // on a phone the lit tab right above names the page
        ForEach(groups) { group in
            Text(groupNames[group.id] ?? group.id).font(.subheadline.weight(.medium)).foregroundStyle(Look.dim)
            box(phone) {
                ForEach(Array(group.rows.enumerated()), id: \.element.id) { i, s in
                    if i > 0 { line }
                    ThaiSettingRow(s: s, m: m)
                }
            }
        }
        Text("ถ้าเกมไม่มีเสียง ให้ปิดโหมดเงียบของเครื่องแล้วเพิ่มเสียง").font(.footnote).foregroundStyle(Look.soft)
    }

    @ViewBuilder private func files(_ phone: Bool) -> some View {
        if !phone { heading("ไฟล์เกมของคุณ", phone) }
        if resources.external {
            box(phone) {
                ForEach(ResourceRole.allCases, id: \.self) { role in
                    if role != .base { line }
                    fileRow(role)
                }
            }
            if !choices.isEmpty { choicesBox(phone) }
            Text("เปิดแอป “ไฟล์” แล้ววางในโฟลเดอร์ \(info("CFBundleDisplayName") as? String ?? "FIFA 23") ของ \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone") เครื่องนี้")
                .font(.subheadline).foregroundStyle(Look.soft)
            Button { resources.rescan() } label: {
                Label("ค้นหาไฟล์อีกครั้ง", systemImage: "arrow.clockwise").font(.body.weight(.medium))
                    .frame(maxWidth: .infinity, minHeight: phone ? 44 : 52).background(Color.white.opacity(0.16), in: .capsule).contentShape(.capsule)
            }.buttonStyle(.plain).disabled(resources.busy)
            if !resources.busy, let report = resources.report, !resources.ready || !report.notes.isEmpty {
                DisclosureGroup("รายละเอียดสำหรับแจ้งปัญหา") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(resources.message)
                        ForEach(Array(report.notes.prefix(20).enumerated()), id: \.offset) { Text($0.element) }
                    }.font(.caption).foregroundStyle(Look.soft).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }.font(.subheadline).tint(Look.text)
            }
        } else {
            Text(bundledProblem == nil ? "ไฟล์เกมอยู่ในแอปแล้ว" : "ไฟล์ในแอปไม่ครบ ให้ติดตั้งแอปใหม่").foregroundStyle(Look.soft)
        }
    }

    /// Several files fit, or the update is for another build: the player picks.
    private func choicesBox(_ phone: Bool) -> some View {
        box(phone) {
            Text(resources.report?.state == .updateMismatch ? "ไฟล์อัปเดตไม่ตรงกับแอปนี้ เลือกว่าจะใช้อะไร" : "พบไฟล์มากกว่าหนึ่งชุด เลือกชุดที่จะใช้")
                .font(.subheadline).foregroundStyle(Look.pink).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            ForEach(choices) { combination in
                line
                Button { resources.choose(combination) } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(combination.update?.name ?? combination.base.name).lineLimit(1)
                            Text(combination.update == nil ? "ตัวเกมอย่างเดียว" : "ตัวเกมกับอัปเดตนี้").font(.caption).foregroundStyle(Look.soft)
                        }
                        Spacer()
                        if combination.id == resources.chosen?.id { Image(systemName: "checkmark").foregroundStyle(Look.mint) }
                    }.frame(minHeight: 52).contentShape(.rect)
                }.buttonStyle(.plain).disabled(resources.busy)
            }
        }
    }

    private var choices: [ResourceCombination] {
        guard let report = resources.report else { return [] }
        return (report.state == .conflict || report.state == .updateMismatch) ? report.combinations : []
    }

    private func file(_ role: ResourceRole) -> ResourceFile? {
        if let chosen = resources.chosen {
            switch role {
            case .base: return chosen.base
            case .update: return chosen.update
            case .keys: return chosen.keys
            }
        }
        guard let report = resources.report else { return nil }
        switch role {
        case .base: return report.bases.first
        case .update: return report.updates.first
        case .keys: return report.keyFiles.first
        }
    }

    private func fileRow(_ role: ResourceRole) -> some View {
        let found = file(role), optional = role == .update
        let hint = role == .base ? "ไฟล์ .xci หรือ .nsp" : optional ? "ไม่มีก็เล่นได้" : "ไฟล์ prod.keys"
        return HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(role.label).font(.body.weight(.medium))
                Text(found == nil ? hint : resources.shown(found)).font(.footnote).foregroundStyle(Look.soft).lineLimit(2)
            }
            Spacer(minLength: 8)
            if resources.busy { ProgressView() } else {
                Text(found != nil ? (resources.ready ? "พร้อม" : "พบแล้ว") : optional ? "ยังไม่มี" : "ยังไม่พบ")
                    .font(.callout.weight(.medium)).foregroundStyle(found != nil ? Look.mint : optional ? Look.soft : Look.pink)
            }
        }.frame(minHeight: 62).accessibilityElement(children: .combine)
    }

    @ViewBuilder private func donate(_ phone: Bool) -> some View {
        let words = phone ? "สนับสนุน\nผมได้ที่นี่ครับ\nขอบคุณครับ ❤️" : "สนับสนุนผมได้ที่นี่ครับ ขอบคุณครับ ❤️"
        SwiftUI.Group {
            if phone {
                HStack(spacing: 18) {
                    qr.frame(width: 256, height: 237)
                    VStack(spacing: 16) { Text(words).font(.headline).multilineTextAlignment(.center); saveButton(phone) }.frame(maxWidth: .infinity)
                }
            } else {
                Text(words).font(.title2.weight(.semibold))
                qr.aspectRatio(933.0 / 864.0, contentMode: .fit)
                saveButton(phone)
            }
        }.onAppear { picture.load() }
    }

    private var qr: some View {
        ZStack {
            Color.white
            if let image = picture.image {
                Image(uiImage: image).resizable().scaledToFit().accessibilityLabel("QR พร้อมเพย์สำหรับสนับสนุน JPCPhone")
            } else if picture.failed {
                Button("โหลดรูปไม่ได้ แตะเพื่อลองใหม่") { picture.load() }.foregroundStyle(Look.navy).padding()
            } else { ProgressView().tint(Look.navy) }
        }.clipShape(.rect(cornerRadius: 18))
    }

    private func saveButton(_ phone: Bool) -> some View {
        Button { picture.save() } label: {
            Label(picture.saved ?? (phone ? "บันทึก" : "บันทึกรูป QR"), systemImage: "square.and.arrow.down").font(.body.weight(.medium))
                .frame(maxWidth: .infinity, minHeight: phone ? 44 : 52).background(Color.white.opacity(0.16), in: .capsule).contentShape(.capsule)
        }.buttonStyle(.plain).disabled(picture.image == nil)
    }

    @ViewBuilder private func about(_ phone: Bool) -> some View {
        heading("เกี่ยวกับแอป", phone)
        box(phone) {
            aboutRow("FIFA 23 Launcher", "by JPCPhone"); line
            aboutRow("รุ่นเกม", (info("CFBundleShortVersionString") as? String) ?? "-"); line
            Link(destination: URL(string: "https://github.com/ohxiaoguang/touchline23")!) { aboutRow("ตัวรันเกม", "Touchline 23 (MIT)") }.buttonStyle(.plain)
        }
        Text("โปรเจกต์อิสระของชุมชน ไม่เกี่ยวข้องกับ EA SPORTS หรือ Nintendo ใช้กับไฟล์เกมของคุณเอง").font(.footnote).foregroundStyle(Look.soft)
    }

    private func aboutRow(_ name: String, _ value: String) -> some View {
        HStack { Text(name); Spacer(); Text(value).foregroundStyle(Look.soft) }.frame(minHeight: 56).contentShape(.rect)
    }
}

extension ResourceRole: CaseIterable {
    public static var allCases: [ResourceRole] { [.base, .update, .keys] }
    var label: String { self == .base ? "ตัวเกม" : self == .update ? "อัปเดต 1.0.3" : "คีย์ของเครื่อง" }
}

// Shows the launcher over the root view controller and calls done once the settings are in the environment; false (done is not called) when there is no launcher
@_cdecl("dm_show_launcher")
public func dmShowLauncher(_ viewController: UnsafeMutableRawPointer, _ done: @convention(c) () -> Void) -> Bool {
    if ProcessInfo.processInfo.environment["DM_LAUNCHER"] == "0" { fputs("launcher: off (DM_LAUNCHER=0)\n", stderr); return false }
    guard let url = Bundle.main.resourceURL?.appendingPathComponent("dm/launcher.json"), let data = try? Data(contentsOf: url) else { return false }
    guard let file = try? JSONDecoder().decode(SettingsFile.self, from: data), !file.settings.isEmpty else { fputs("[RED] launcher: dm/launcher.json cannot be read; starting the game\n", stderr); return false }
    let parent = Unmanaged<UIViewController>.fromOpaque(viewController).takeUnretainedValue()
    let model = LauncherModel(file.settings + [padLabels])
    var host: UIViewController?
    let view = LauncherView(m: model) {
        guard let h = host else { return }
        host = nil
        model.apply()
        h.dismiss(animated: false) { done() }
    }
    let h = UIHostingController(rootView: view)
    h.modalPresentationStyle = .fullScreen
    host = h
    parent.present(h, animated: false)
    fputs("launcher: \(file.settings.count) settings shown\n", stderr)
    return true
}
