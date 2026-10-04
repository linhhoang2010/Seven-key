import SwiftUI
import UIKit
#if os(macOS)
import AppKit
#endif

// MARK: - 1. API & Auth Manager
// MARK: - KeyAuthManager
// API: GET https://appfluxcore.site/api/fluxcore_check.php?key=<KEY>
// Response: { "valid": bool, "expires_at": string, "app_name": string }
// MARK: - KeyAuthManager
// API: GET https://appfluxcore.site/api/fluxcore_check.php?key=<KEY>
// Response: { valid, expires_at, app_name, lifetime, note, message }
// Mirrors checkkey.html exactly.
class KeyAuthManager: ObservableObject {
    // ── Persistent storage ──
    @AppStorage("saved_key")      var savedKey:     String = ""
    @AppStorage("key_name")       var keyName:      String = ""
    @AppStorage("key_duration")   var keyDuration:  String = ""
    @AppStorage("key_expiry")     var keyExpiry:    String = ""
    @AppStorage("key_note")       var keyNote:      String = ""
    @AppStorage("key_lifetime")   var keyLifetime:  Bool   = false
    @AppStorage("key_expiry_timestamp") var keyExpiryTimestamp: Double = 0

    // ── Runtime state ──
    @Published var isAuthorized:      Bool  = false
    @Published var isAuthenticating:  Bool  = true
    @Published var errorMessage:      String? = nil
    @Published var isMaintenanceMode: Bool  = false
    @Published var isPatchVisible:    Bool  = true
    @Published var isExitingApp:      Bool  = false
    @Published var isActivationTransitioning: Bool = false
    @Published private(set) var patchRemainingSeconds: TimeInterval?
    @Published private(set) var patchAccessWarning: String?

    // Verification is cancellable so logging out cannot be followed by a stale
    // network response that re-authorizes the UI or races the key-login screen.
    private var verificationTask: URLSessionDataTask?
    private var verificationSession: URLSession?
    private var verificationGeneration: UInt64 = 0
    private var patchPolicyTask: Task<Void, Never>?
    private var runtimeStatusTask: Task<Void, Never>?

    // ── Obfuscated endpoint (XOR 0x5A) ──
    // Decoded: https://appfluxcore.site/api/fluxcore_check.php?key=
    private var apiBaseURL: String {
        let b: [UInt8] = [0x32, 0x2e, 0x2e, 0x2a, 0x29, 0x60, 0x75, 0x75, 0x3b, 0x2a, 0x2a, 0x3c, 0x36, 0x2f, 0x22, 0x39, 0x35, 0x28, 0x3f, 0x74, 0x29, 0x33, 0x2e, 0x3f, 0x75, 0x3b, 0x2a, 0x33, 0x75, 0x3c, 0x36, 0x2f, 0x22, 0x39, 0x35, 0x28, 0x3f, 0x5, 0x39, 0x32, 0x3f, 0x39, 0x31, 0x74, 0x2a, 0x32, 0x2a, 0x65, 0x31, 0x3f, 0x23, 0x67]
        return String(bytes: b.map { $0 ^ 0x5A }, encoding: .utf8) ?? ""
    }

    private func endpoint(for key: String) -> URL? {
        let safe = key.addingPercentEncoding(
            withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-_"))) ?? key
        return URL(string: apiBaseURL + safe)
    }

    // ── Format date string — mirrors fmtDate() in HTML ──
    private static func parseDate(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let normalized = raw.replacingOccurrences(of: " ", with: "T")
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withDashSeparatorInDate,
                             .withColonSeparatorInTime, .withFullDate]
        if let date = iso.date(from: normalized) { return date }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss",
                       "yyyy-MM-dd HH:mm", "yyyy-MM-dd'T'HH:mm"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: raw) { return date }
        }
        return nil
    }

    private static func formatDate(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "Không giới hạn" }
        // Try ISO-style: "2026-12-31 23:59:59" or "2026-12-31T23:59:59"
        let normalized = raw.replacingOccurrences(of: " ", with: "T")
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withDashSeparatorInDate,
                             .withColonSeparatorInTime, .withFullDate]
        let parsed = fmt.date(from: normalized)
            ?? {
                let f2 = DateFormatter()
                f2.locale = Locale(identifier: "vi_VN")
                f2.dateFormat = "yyyy-MM-dd HH:mm:ss"
                return f2.date(from: raw)
            }()
        guard let d = parsed else { return raw }
        let out = DateFormatter()
        out.locale     = Locale(identifier: "vi_VN")
        out.dateFormat = "HH:mm - dd/MM/yyyy"
        return out.string(from: d)
    }

    func verifyKey(inputKey: String? = nil) {
        verificationGeneration &+= 1
        let generation = verificationGeneration

        verificationTask?.cancel()
        verificationTask = nil
        verificationSession?.invalidateAndCancel()
        verificationSession = nil

        isAuthenticating = true
        errorMessage     = nil

        let key = (inputKey ?? savedKey)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()

        guard !key.isEmpty else {
            isAuthorized = false
            isAuthenticating = false
            return
        }
        guard let url = endpoint(for: key) else {
            errorMessage     = "Lỗi cấu hình API"
            isAuthenticating = false
            return
        }

        var req = URLRequest(url: url)
        req.httpMethod  = "GET"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("ThreeOneOSFive/1.0 CFNetwork", forHTTPHeaderField: "User-Agent")
        req.cachePolicy = .reloadIgnoringLocalCacheData

        let cfg  = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest  = 20
        cfg.timeoutIntervalForResource = 35
        cfg.waitsForConnectivity       = true

        let delegate = _RedirectDelegate()
        let session  = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        verificationSession = session

        let task = session.dataTask(with: req) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self, self.verificationGeneration == generation else { return }
                self.verificationTask = nil
                self.verificationSession?.finishTasksAndInvalidate()
                self.verificationSession = nil
                self.isAuthenticating = false

                // ── Network errors ──
                if let err = error as NSError? {
                    switch err.code {
                    case NSURLErrorHTTPTooManyRedirects:
                        self.errorMessage = "Server chuyển hướng quá nhiều lần — liên hệ Admin"
                    case NSURLErrorTimedOut:
                        self.errorMessage = "Hết thời gian kết nối — kiểm tra mạng"
                    case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost:
                        self.errorMessage = "Không có kết nối Internet"
                    case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost:
                        self.errorMessage = "Không thể kết nối máy chủ"
                    default:
                        self.errorMessage = "Lỗi kết nối máy chủ"
                    }
                    return
                }

                // ── Parse JSON ──
                guard let data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                else {
                    self.errorMessage = "Phản hồi máy chủ không hợp lệ"
                    return
                }

                // ── API contract (mirrors checkkey.html render()) ──
                let valid    = json["valid"]      as? Bool   ?? false
                let expiresAt = json["expires_at"] as? String
                let appName  = json["app_name"]   as? String ?? "Thành Viên VIP"
                let lifetime = json["lifetime"]   as? Bool   ?? false
                let note     = json["note"]        as? String ?? ""
                let message  = json["message"]     as? String
                    ?? json["msg"]    as? String
                    ?? json["error"]  as? String

                if valid {
                    self.isAuthorized   = true
                    self.savedKey       = key
                    self.keyName        = appName
                    self.keyLifetime    = lifetime
                    self.keyNote        = note
                    self.keyDuration    = lifetime ? "Vĩnh viễn" : "Có thời hạn"
                    self.keyExpiry      = lifetime
                        ? "Vĩnh viễn"
                        : KeyAuthManager.formatDate(expiresAt)
                    self.keyExpiryTimestamp = lifetime
                        ? 0
                        : (KeyAuthManager.parseDate(expiresAt)?.timeIntervalSince1970 ?? 0)
                    self.isPatchVisible = true
                    self.errorMessage   = nil
                    self.isActivationTransitioning = true
                    self.startPatchAccessPolicyMonitor()
                     self.startRuntimeStatusMonitor()

                    // Authentication always succeeds independently of maintenance.
                    // If maintenance is active, restrict the already-authenticated
                    // session to Home instead of bypassing key validation.
                    if AppRuntimeConfig.shared.maintenanceMode {
                        self.enterMaintenanceMode()
                    }

                    let transitionDuration = AppearanceSettings.shared.animationsEnabled ? 1.15 : 0.05
                    DispatchQueue.main.asyncAfter(deadline: .now() + transitionDuration) { [weak self] in
                        self?.isActivationTransitioning = false
                    }
                } else {
                    self.isAuthorized = false
                    self.savedKey     = ""
                    self.keyName      = ""
                    self.keyDuration  = ""
                    self.keyExpiry    = ""
                    self.keyNote      = ""
                    self.keyLifetime  = false
                    self.errorMessage = message ?? "Key không hợp lệ hoặc đã hết hạn"
                }
            }
        }
        verificationTask = task
        task.resume()
    }

    private func startPatchAccessPolicyMonitor() {
        patchPolicyTask?.cancel()
        patchPolicyTask = nil
        patchRemainingSeconds = PatchAccessPolicy.remainingSeconds()
        patchAccessWarning = nil

        guard PatchAccessPolicy.remainingSeconds() != nil else { return }

        patchPolicyTask = Task { @MainActor [weak self] in
            var cleanupTriggered = false

            while !Task.isCancelled {
                guard let self, self.isAuthorized else { return }

                let remaining = PatchAccessPolicy.remainingSeconds()
                self.patchRemainingSeconds = remaining

                if let remaining {
                    if remaining <= PatchAccessPolicy.warningWindow {
                        self.isPatchVisible = false
                        self.patchAccessWarning = "Key sắp hết hạn (≤ 3600 giây). Tất cả Patch đã được khóa và hệ thống đang khôi phục file gốc."

                        if !cleanupTriggered {
                            cleanupTriggered = true
                            let result = await Task.detached(priority: .utility) {
                                PatchAccessPolicy.enforce()
                            }.value

                            guard !Task.isCancelled else { return }

                            if !result.failed.isEmpty {
                                self.patchAccessWarning = "Key sắp hết hạn; một số Patch cũ chưa thể khôi phục tự động. Vui lòng kiểm tra lại file gốc."
                            }
                        }
                    } else {
                        self.patchAccessWarning = nil
                    }
                }

                do {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                } catch {
                    return
                }
            }
        }
    }

    private func startRuntimeStatusMonitor() {
        runtimeStatusTask?.cancel()
        runtimeStatusTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                _ = await AppRuntimeConfig.shared.refresh()
                let config = AppRuntimeConfig.shared
                if config.appLocked || config.maintenanceMode {
                    if !self.isMaintenanceMode {
                        self.enterMaintenanceMode()
                    }
                } else if self.isMaintenanceMode && !self.savedKey.isEmpty {
                    self.leaveMaintenanceMode()
                }
                let seconds = max(5.0, config.maintenanceInterval)
                do {
                    try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                } catch {
                    return
                }
            }
        }
    }

    func enterMaintenanceMode() {
        verificationGeneration &+= 1
        verificationTask?.cancel()
        verificationTask = nil
        verificationSession?.invalidateAndCancel()
        verificationSession = nil
        isMaintenanceMode = true
        isAuthorized = true
        isAuthenticating = false
        isPatchVisible = false
        isExitingApp = false
        errorMessage = nil
    }

    func leaveMaintenanceMode() {
        isMaintenanceMode = false
        isPatchVisible = true
        if savedKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            isAuthorized = false
        }
    }

    /// Clears the key and deterministically returns ContentView to KeyActivationView.
    /// Any in-flight verification is invalidated first, preventing a late callback
    /// from restoring the authorized state after logout.
    func logout() {
        patchPolicyTask?.cancel()
        patchPolicyTask = nil
        runtimeStatusTask?.cancel()
        runtimeStatusTask = nil
        verificationGeneration &+= 1
        verificationTask?.cancel()
        verificationTask = nil
        verificationSession?.invalidateAndCancel()
        verificationSession = nil

        ["saved_key","key_name","key_duration","key_expiry","key_note","key_expiry_timestamp"].forEach {
            UserDefaults.standard.removeObject(forKey: $0)
        }
        UserDefaults.standard.set(false, forKey: "key_lifetime")

        savedKey = ""
        keyName = ""
        keyDuration = ""
        keyExpiry = ""
        keyExpiryTimestamp = 0
        keyNote = ""
        keyLifetime = false

        errorMessage = nil
        isAuthenticating = false
        isAuthorized = false
        isPatchVisible = true
        patchRemainingSeconds = nil
        patchAccessWarning = nil
        isExitingApp = false
        isMaintenanceMode = false
    }

    private func triggerMaintenanceSequence() {
        isExitingApp = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { exit(0) }
    }
}

// MARK: _RedirectDelegate
private final class _RedirectDelegate: NSObject, URLSessionTaskDelegate {
    private var hops = 0
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        hops += 1
        guard hops <= 2 else { completionHandler(nil); return }
        var r = request
        if var c = URLComponents(url: request.url ?? URL(string: "https://")!,
                                 resolvingAgainstBaseURL: false), c.scheme == "http" {
            c.scheme = "https"; r.url = c.url ?? request.url
        }
        completionHandler(r)
    }
}

private struct KeyExpirationWarningBanner: View {
    let message: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .bold))
            Text(message)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .multilineTextAlignment(.leading)
                .lineLimit(3)
            Spacer(minLength: 0)
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.yellow.opacity(0.35), lineWidth: 1)
        )
        .shadow(radius: 8)
    }
}

// MARK: - 2. Maintenance view
struct MaintenanceView: View {
    @ObservedObject var config: AppRuntimeConfig
    @State private var isPresented = true
    @State private var timer: Timer?

    var body: some View {
        ZStack {
            Color.black.opacity(0.66)
                .ignoresSafeArea()
                .blur(radius: isPresented ? 0 : 0.1)

            if isPresented {
                VStack(spacing: 18) {
                    Image(systemName: "wrench.and.screwdriver.fill")
                        .font(.system(size: 42, weight: .bold))
                        .foregroundStyle(AppTheme.accent)
                        .shadow(color: AppTheme.accent.opacity(0.65), radius: 16)

                    Text("HỆ THỐNG BẢO TRÌ")
                        .font(.system(size: 24, weight: .black, design: .rounded))
                        .foregroundStyle(.white)

                    Text(config.maintenanceNotice)
                        .font(.system(size: config.maintenanceFontSize, weight: .medium, design: .rounded))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white.opacity(0.88))
                        .fixedSize(horizontal: false, vertical: true)

                    if !config.updateBoxButtonURL.isEmpty,
                       let updateURL = URL(string: config.updateBoxButtonURL) {
                        Button {
                            UIApplication.shared.open(updateURL)
                        } label: {
                            Label(config.updateBoxButtonText, systemImage: "arrow.down.circle.fill")
                                .font(.system(size: 14, weight: .bold))
                                .frame(maxWidth: .infinity, minHeight: 50)
                        }
                        .buttonStyle(.borderedProminent)
                    }

                    let legacyButtons = config.maintenanceButtons.filter { $0.url != config.updateBoxButtonURL }
                    if !legacyButtons.isEmpty {
                        ForEach(legacyButtons) { button in
                            Button(button.label) {
                                guard let url = URL(string: button.url) else { return }
                                UIApplication.shared.open(url)
                            }
                            .buttonStyle(.bordered)
                            .frame(maxWidth: .infinity)
                        }
                    }

                    Button("Đóng") {
                        isPresented = false
                    }
                    .buttonStyle(.bordered)
                }
                .padding(28)
                .frame(maxWidth: 560)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 30, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 30, style: .continuous)
                        .stroke(.white.opacity(0.13), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.55), radius: 40, y: 20)
                .padding(.horizontal, 20)
                .transition(.scale(scale: 0.94).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.38, dampingFraction: 0.82), value: isPresented)
        .onAppear { scheduleTimer() }
        .onDisappear {
            timer?.invalidate()
            timer = nil
        }
    }

    private func scheduleTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: config.maintenanceInterval, repeats: true) { _ in
            DispatchQueue.main.async { isPresented = true }
        }
        RunLoop.main.add(timer!, forMode: .common)
    }
}

// MARK: - 3. Key Activation view
/// Premium activation surface shared by first-launch and re-authentication flows.
/// The wallpaper remains visible outside the protected card, while the card and
/// input control use layered materials/tints so app content cannot bleed through.
// MARK: - KeyActivationView
/// Modern monochrome key-login screen.
/// The key is the first user-facing gate; patch/video startup begins only
/// after successful verification.
struct KeyActivationView: View {
    @ObservedObject var authManager: KeyAuthManager
    @State private var inputKey:       String = ""
@State private var keyVisible:    Bool   = false
    @State private var appeared:       Bool   = false
    @State private var cardSlid:       Bool   = false
    @State private var showDevMenu:    Bool   = false
    @State private var btnPressed:     Bool   = false
    @State private var moonbeamOffset: CGFloat = -1.35
    @FocusState private var focused:   Bool
    @ObservedObject private var appearance = AppearanceSettings.shared
    @State private var showSettingsSheet = false

    private var isFuturisticTheme: Bool {
        appearance.appThemeMode == .futuristic
    }

    private var primaryTextColor: Color {
        isFuturisticTheme ? .white : Color.black.opacity(0.88)
    }

    private var secondaryTextColor: Color {
        isFuturisticTheme ? cMuted : Color.black.opacity(0.56)
    }

    private var loginBackgroundColor: Color {
        appearance.resolvedKeyLoginBackgroundColor
    }

    private var loginBorderColor: Color {
        // Fixed modern dark-tech accent: charcoal/graphite for the monochrome login UI.
        Color(red: 0.34, green: 0.39, blue: 0.46)
    }

    private var loginCornerRadius: CGFloat {
        CGFloat(min(max(appearance.keyLoginCornerRadius, 12), 36))
    }

    // Monochrome tech palette
    private let cAccent  = Color.white
    private let cGreen   = Color.white
    private let cRed     = Color.white
    private let cWarn    = Color(red: 1.000, green: 0.718, blue: 0.012)  // #ffb703
    private let cBG1     = Color.black
    private let cBG2     = Color(red: 0.10, green: 0.11, blue: 0.13)
    private let cMuted   = Color.white.opacity(0.62)
    private let cCard    = Color.black.opacity(0.88)

    var body: some View {
        ZStack {
            // ── Background: animated gradient matching HTML ──
            ZStack {
                LinearGradient(
                    colors: isFuturisticTheme
                        ? [loginBackgroundColor, Color(red: 0.015, green: 0.02, blue: 0.04)]
                        : [loginBackgroundColor, Color.white.opacity(0.96)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                // Radial accents
                RadialGradient(colors: [cAccent.opacity(isFuturisticTheme ? 0.13 : 0.05), .clear],
                               center: .init(x: 0.1, y: -0.05),
                               startRadius: 0, endRadius: 650)
                RadialGradient(colors: [cGreen.opacity(isFuturisticTheme ? 0.10 : 0.035), .clear],
                               center: .init(x: 1.1, y: 0.1),
                               startRadius: 0, endRadius: 520)
                // Background wallpaper if set
                GlobalBackground().opacity(isFuturisticTheme ? 0.16 : 0.05)
            }
            .ignoresSafeArea()

            // ── Content: mathematically centered in the available screen ──
            GeometryReader { geometry in
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 0) {
                        loginCard
                            .frame(maxWidth: 460)
                            .frame(maxWidth: .infinity)
                            .offset(y: cardSlid ? 0 : 24)
                            .opacity(cardSlid ? 1 : 0)
                    }
                    .frame(minHeight: max(geometry.size.height, 1),
                           alignment: .center)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 20)
                }
                .scrollIndicators(.hidden)
            }
        }
        .overlay {
            if showDevMenu {
                DevInfoPopup(isPresented: $showDevMenu)
                    .transition(.asymmetric(
                        insertion: .move(edge: .bottom).combined(with: .opacity),
                        removal:   .move(edge: .bottom).combined(with: .opacity)
                    ))
                    .zIndex(100)
            }
        }
        .animation(.spring(response: 0.38, dampingFraction: 0.82), value: showDevMenu)
        .animation(.easeOut(duration: 0.20), value: authManager.isAuthenticating)
        .animation(.spring(response: 0.32, dampingFraction: 0.78), value: authManager.errorMessage)
        .onAppear {
            inputKey = authManager.savedKey
            withAnimation(.timingCurve(0.2, 0.8, 0.2, 1, duration: 0.55)) { cardSlid = true }
            withAnimation(.spring(response: 0.60, dampingFraction: 0.82).delay(0.15)) { appeared = true }
        }
    }

    // ── Main glass card ──
    private var loginCard: some View {
        VStack(spacing: 0) {
            // ─ Logo row (mirrors .logo) ─
            HStack(spacing: 12) {
                // Badge with key icon + warn glow
                ZStack {
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .fill(
                            RadialGradient(colors: [Color.white.opacity(0.08), .clear],
                                           center: .init(x: 0.3, y: 0.2),
                                           startRadius: 0, endRadius: 46)
                        )
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .fill(LinearGradient(colors: [Color(red: 0.11, green: 0.08, blue: 0.20),
                                                      Color(red: 0.04, green: 0.03, blue: 0.08)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundColor(cAccent)
                }
                .frame(width: 46, height: 46)
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .stroke(Color.clear, lineWidth: 0)
                )
                .shadow(color: cAccent.opacity(0.40), radius: 10)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Kiểm tra License Key")
                        .font(.system(size: 19, weight: .bold))
                        .foregroundColor(primaryTextColor)
                    Text("APP FLUXCORE")
                        .font(.system(size: 12.5))
                        .foregroundColor(secondaryTextColor)
                }
                Spacer()
            }
            .padding(.horizontal, 30)
            .padding(.top, 34)
            .padding(.bottom, 24)

            Divider()
                .background((isFuturisticTheme ? Color.white : Color.black).opacity(0.10))
                .padding(.horizontal, 30)

            // ─ Input + button ─
            VStack(spacing: 14) {

                // Label
                HStack {
                    Text("Nhập Key")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(secondaryTextColor)
                    Spacer()
                }

                // Input field
                keyField

                // Action button
                activateButton

                // ─ Result card (mirrors res-card) ─
                if authManager.isAuthenticating {
                    loadingRow
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                if let err = authManager.errorMessage {
                    errorCard(err)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                if authManager.isAuthorized {
                    successCard
                        .transition(.opacity.combined(with: .scale(scale: 0.97)))
                }

            }
            .padding(.horizontal, 30)
            .padding(.vertical, 24)

            // ─ Developer Info (below card, matches .foot) ─
            DeveloperInfoCard {
                withAnimation(.spring(response: 0.36, dampingFraction: 0.82)) { showDevMenu = true }
            }
            .padding(.horizontal, 30)
            .padding(.bottom, 30)
            .opacity(appeared ? 1 : 0)
            .offset(y: appeared ? 0 : 12)
            .animation(.spring(response: 0.55, dampingFraction: 0.88).delay(0.12), value: appeared)
        }
        .background {
            // Production login surface: deep pitch-black with a subtle technical tint.
            RoundedRectangle(cornerRadius: loginCornerRadius, style: .continuous)
                .fill(Color(red: 0.008, green: 0.010, blue: 0.016))
                .overlay {
                    RoundedRectangle(cornerRadius: loginCornerRadius, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(0.022),
                                    Color.clear,
                                    cAccent.opacity(0.025)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                }
        }
        .overlay {
            LoginMoonbeam(
                offset: moonbeamOffset,
                accent: cAccent,
                enabled: appearance.animationsEnabled
            )
            .clipShape(RoundedRectangle(cornerRadius: loginCornerRadius, style: .continuous))
            .allowsHitTesting(false)
        }
        .overlay {
            RoundedRectangle(cornerRadius: loginCornerRadius, style: .continuous)
                .stroke(
                    loginBorderColor.opacity(0.72),
                    lineWidth: max(CGFloat(appearance.keyLoginBorderWidth), 1.0)
                )
                .shadow(
                    color: Color.black.opacity(0.82),
                    radius: 18
                )
        }
        .shadow(color: .black.opacity(0.78), radius: 34, y: 18)
        .onAppear {
            guard appearance.animationsEnabled else {
                moonbeamOffset = 0.10
                return
            }
            moonbeamOffset = -1.35
            withAnimation(
                .linear(duration: max(3.8, 6.0 * appearance.animationDurationMultiplier))
                    .repeatForever(autoreverses: false)
            ) {
                moonbeamOffset = 1.35
            }
        }
    }

    // ── Secure key input field ──
    private var keyField: some View {
        HStack(spacing: 8) {
            Group {
                if keyVisible {
                    TextField("XXXX-XXXX-XXXX-XXXX", text: $inputKey)
                } else {
                    SecureField("XXXX-XXXX-XXXX-XXXX", text: $inputKey)
                }
            }
            .textInputAutocapitalization(.characters)
            .autocorrectionDisabled()
            .focused($focused)
            .foregroundColor(primaryTextColor)
            .font(.system(size: 15, design: .monospaced))
            .tint(cAccent)
            .onChange(of: inputKey) { v in
                let upper = v.uppercased()
                if upper != v { inputKey = upper }
            }
            .onSubmit { submit() }

            Button {
                guard !inputKey.isEmpty else { return }
                UIPasteboard.general.string = inputKey
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } label: {
                Image(systemName: "doc.on.doc.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(cAccent)
                    .frame(width: 34, height: 34)
                    .background(cAccent.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .buttonStyle(.plain).techButtonChrome()
            .disabled(inputKey.isEmpty)
            .accessibilityLabel("Sao chép Key")

            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    keyVisible.toggle()
                }
            } label: {
                Image(systemName: keyVisible ? "eye.slash.fill" : "eye.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(keyVisible ? cAccent : secondaryTextColor)
                    .frame(width: 34, height: 34)
                    .background(
                        (keyVisible ? cAccent : Color.white).opacity(0.10),
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                    )
            }
            .buttonStyle(.plain).techButtonChrome()
            .accessibilityLabel(keyVisible ? "Ẩn Key" : "Hiện Key")

            Button {
                guard let p = UIPasteboard.general.string else { return }
                withAnimation(.easeInOut(duration: 0.16)) {
                    inputKey = p.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                }
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            } label: {
                Image(systemName: "doc.on.clipboard.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(cAccent)
                    .frame(width: 34, height: 34)
                    .background(cAccent.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .buttonStyle(.plain).techButtonChrome()
            .accessibilityLabel("Dán Key")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(isFuturisticTheme ? Color.black.opacity(0.42) : Color.white.opacity(0.78))
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(
                    focused
                        ? Color(red: 0.42, green: 0.48, blue: 0.56).opacity(0.78)
                        : Color(red: 0.20, green: 0.24, blue: 0.29).opacity(0.92),
                    lineWidth: focused ? 1.15 : 0.85
                )
                .shadow(
                    color: focused ? Color.black.opacity(0.65) : .clear,
                    radius: 7
                )
        }
        .animation(.easeInOut(duration: 0.18), value: focused)
    }

    // ── Activate button (monochrome tech treatment) ──
    private var activateButton: some View {
        Button { submit() } label: {
            HStack(spacing: 8) {
                if authManager.isAuthenticating {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(0.85)
                        .transition(.opacity)
                } else {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 15, weight: .bold))
                }
                Text(authManager.isAuthenticating ? "Đang kiểm tra..." : "Kích Hoạt Key")
                    .fontWeight(.bold)
                    .font(.system(size: 14.5))
            }
            .frame(maxWidth: .infinity, minHeight: 50)
            .padding(.horizontal, 18)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).techButtonChrome()
        .foregroundColor(primaryTextColor)
        .background(
            LinearGradient(
                colors: [
                    Color(red: 0.055, green: 0.067, blue: 0.082),
                    Color(red: 0.015, green: 0.020, blue: 0.028),
                    Color(red: 0.095, green: 0.112, blue: 0.135)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(Color.clear, lineWidth: 0)
        }
        .shadow(color: Color.black.opacity(0.70), radius: 16, y: 8)
        .scaleEffect(btnPressed ? 0.97 : 1.0)
        .brightness(btnPressed ? -0.04 : 0)
        .animation(.easeOut(duration: 0.12), value: btnPressed)
        .simultaneousGesture(DragGesture(minimumDistance: 0)
            .onChanged { _ in btnPressed = true }
            .onEnded   { _ in btnPressed = false }
        )
        .disabled(authManager.isAuthenticating || inputKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        .opacity(inputKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.62 : 1)
    }

    // ── Loading row ──
    private var loadingRow: some View {
        HStack(spacing: 10) {
            ProgressView().tint(cAccent).scaleEffect(0.85)
            Text("Đang kiểm tra key...")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(secondaryTextColor)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(cAccent.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.clear, lineWidth: 0)
        }
    }

    // ── Error card (res-bad) ──
    private func errorCard(_ msg: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header row
            HStack(spacing: 10) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(cRed)
                Text(msg)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(Color(red: 1.0, green: 0.561, blue: 0.639)) // #ff8fa3
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 14)
        }
        .background(cRed.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.clear, lineWidth: 0)
        }
    }

    // ── Success card (res-ok) ──
    private var successCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(cGreen)
                Text("Key hợp lệ")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(Color(red: 0.357, green: 0.890, blue: 0.643)) // #5be3a4
                Spacer()
                // Logout
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.78)) {
                        authManager.logout()
                        inputKey = ""
                    }
                } label: {
                    Image(systemName: "rectangle.portrait.and.arrow.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(cRed)
                }
                .buttonStyle(.plain).techButtonChrome()
                .accessibilityLabel("Đăng xuất key")
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 10)

            Divider().background((isFuturisticTheme ? Color.white : Color.black).opacity(0.08)).padding(.horizontal, 18)

            // Rows (mirrors row() in HTML)
            VStack(spacing: 0) {
                resultRow(key: "Ứng dụng",    value: authManager.keyName,
                          isMono: false)
                resultRow(key: "Hạn sử dụng", value: authManager.keyExpiry,
                          isMono: true)
                if !authManager.keyNote.isEmpty {
                    resultRow(key: "Ghi chú", value: authManager.keyNote, isMono: false)
                }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 14)
        }
        .background(cGreen.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.clear, lineWidth: 0)
        }
    }

    // ── Table row ──
    private func resultRow(key: String, value: String, isMono: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(key)
                .font(.system(size: 13))
                .foregroundColor(secondaryTextColor)
            Spacer()
            Text(value)
                .font(isMono
                      ? .system(size: 13, weight: .semibold, design: .monospaced)
                      : .system(size: 13, weight: .semibold))
                .foregroundColor(primaryTextColor)
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 6)
        .overlay(alignment: .top) {
            Divider().background((isFuturisticTheme ? Color.white : Color.black).opacity(0.06))
        }
    }

    // ── Submit ──
    private func submit() {
        focused = false
        let trimmed = inputKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !authManager.isAuthenticating else { return }
        withAnimation(.easeOut(duration: 0.18)) {
            authManager.verifyKey(inputKey: trimmed)
        }
    }
}

// MARK: - 4. ContentView
struct ContentView: View {
    @EnvironmentObject private var startupLoader: StartupResourceLoader
    @StateObject private var authManager = KeyAuthManager()
    @StateObject private var chatService = FluxChatService.shared
    @ObservedObject private var runtimeConfig = AppRuntimeConfig.shared
    @ObservedObject private var appearance = AppearanceSettings.shared
    @State private var showSettingsSheet = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var showReentryAnimation = false
    @State private var hasEnteredBackground = false
    @State private var startupComplete = false
    @State private var startupTask: Task<Void, Never>?


    var body: some View {
        ZStack {
            if authManager.isAuthorized && (startupComplete || authManager.isMaintenanceMode) {
                DashboardView(authManager: authManager)
                    .tint(appearance.resolvedGlobalAccent)
                    .imageScale(.small)
                    .opacity(appearance.globalOpacity)
            }

            FluxStatusNotificationBanner()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(.top, 10)
                .padding(.trailing, 12)
                .zIndex(9_000)
                .allowsHitTesting(false)

            if authManager.isAuthorized, let warning = authManager.patchAccessWarning {
                KeyExpirationWarningBanner(message: warning)
                    .padding(.horizontal, 14)
                    .padding(.top, 54)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .zIndex(9_500)
                    .allowsHitTesting(false)
            }

            if authManager.isAuthorized && chatService.passwordGateRequired && !chatService.passwordGateUnlocked {
                FluxPasswordGateView(
                    key: authManager.savedKey,
                    service: chatService
                )
                .transition(.opacity.combined(with: .scale(scale: 0.98)))
                .zIndex(9_900)
            }

            if authManager.isAuthorized && !startupComplete && !authManager.isMaintenanceMode {
                StartupLoadingView(
                    loader: startupLoader,
                    onSkipFailedPatch: {
                        guard startupLoader.canSkipFailedPatch else { return }
                        startupLoader.skipFailedPatch()
                        startupComplete = true
                    }
                )
                .transition(.opacity)
                .zIndex(9_800)
            }

            if authManager.isMaintenanceMode {
                MaintenanceView(config: AppRuntimeConfig.shared)
                    .transition(.opacity)
                    .zIndex(1000)
            } else if authManager.isExitingApp {
                MaintenanceView(config: AppRuntimeConfig.shared)
                    .transition(.opacity)
                    .zIndex(1000)
            } else if !authManager.isAuthorized {
                KeyActivationView(authManager: authManager).transition(.opacity).zIndex(999)
            }

            if authManager.isActivationTransitioning {
                LicenseActivationTransitionView()
                    .transition(.opacity)
                    .zIndex(2_000)
            }

            if showReentryAnimation {
                AppReentryAnimationView()
                    .transition(.opacity)
                    .zIndex(2_100)
            }
        }
        .overlay(alignment: .topTrailing) {
            if authManager.isAuthorized && startupComplete && !authManager.isMaintenanceMode {
                Button {
                    showSettingsSheet = true
                } label: {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(Circle().stroke(AppTheme.accent.opacity(0.42), lineWidth: 1))
                        .shadow(color: AppTheme.accent.opacity(0.22), radius: 10)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cài đặt")
                .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .topTrailing)))
            }
        }
                .sheet(isPresented: $showSettingsSheet) {
            NavigationStack {
                SettingsView(showsDoneButton: false)
            }
        }
        .onAppear {
            Task { @MainActor in
                await DeveloperInfoConfig.shared.refresh()
            }
            // Authentication is the first startup gate. Do not perform runtime,
            // patch, or video loading before the key has been verified.
            authManager.leaveMaintenanceMode()
            authManager.verifyKey()
        }
        .onChange(of: authManager.isAuthorized) { authorized in
            startupTask?.cancel()
            startupTask = nil
            startupComplete = false

            guard authorized, !authManager.isMaintenanceMode else { return }

            startupTask = Task { @MainActor in
                // Resolve the Key password gate before exposing the application UI.
                await chatService.prepareForAppLaunch(key: authManager.savedKey)
                // This is the first point where patch/video resource loading may
                // start. It is reached only after successful key verification.
                let ready = await startupLoader.start()
                guard !Task.isCancelled else { return }
                if ready {
                    // Hold the success state long enough for the user to see it.
                    try? await Task.sleep(for: .milliseconds(1400))
                    guard !Task.isCancelled else { return }
                    startupComplete = true
                    if FluxCoreAudioPlayer.shared.shouldPlayOnLaunch {
                        FluxCoreAudioPlayer.shared.play()
                    }
                    FloatingWindowManager.shared.show()
                }
            }
        }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .inactive, .background:
                hasEnteredBackground = phase == .background
                // Flush the lightweight UI snapshot at lifecycle boundaries.
                
            case .active:
                Task { @MainActor in
                    let loaded = await runtimeConfig.refresh()
                    guard loaded else { return }
                    if runtimeConfig.appLocked || runtimeConfig.maintenanceMode {
                        if authManager.isAuthorized || runtimeConfig.appLocked {
                            authManager.enterMaintenanceMode()
                        }
                    } else if authManager.isMaintenanceMode {
                        authManager.leaveMaintenanceMode()
                        authManager.verifyKey()
                    }
                }

                guard hasEnteredBackground else { break }
                hasEnteredBackground = false
                guard appearance.animationsEnabled else { return }
                showReentryAnimation = true
                let duration = max(0.18, 0.46 * appearance.animationDurationMultiplier)
                DispatchQueue.main.asyncAfter(deadline: .now() + duration) {
                    guard !hasEnteredBackground else { return }
                    showReentryAnimation = false
                }
            default:
                break
            }
        }
        .animation(
            appearance.animationsEnabled
                ? .easeInOut(duration: 0.30 * appearance.animationDurationMultiplier)
                : nil,
            value: showReentryAnimation
        )
        .animation(.easeInOut(duration: 0.38), value: authManager.isAuthorized)
        .animation(.easeInOut(duration: 0.38), value: authManager.isMaintenanceMode)
        .preferredColorScheme(appearance.appThemeMode.swiftUIScheme)
    }


}

// MARK: - 5. Tab label
private struct CompactTabLabel: View {
    let title: String; let systemImage: String
    @ViewBuilder var body: some View {
        if let img = UIImage(
            systemName: systemImage,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)
        )?.withRenderingMode(.alwaysTemplate) {
            Image(uiImage: img)
        } else {
            Image(systemName: systemImage).font(.system(size: 17, weight: .medium))
        }
        Text(title)
    }
}

private extension AppSection {

    var titleKey: String {
        switch self {
        case .home:       return "tab.home"
        case .files:      return "tab.files"
        case .patches:    return "tab.patches"
        case .cleaner:    return "tab.cleaner"
        case .wallpapers: return "tab.wallpapers"
        case .chat:      return "tab.chat"
        case .account:   return "tab.account"
        }
    }
    var systemImage: String {
        switch self {
        case .home:       return "house.fill"
        case .files:      return "folder.fill"
        case .patches:    return "app.fill"
        case .cleaner:    return "sparkles"
        case .wallpapers: return "photo.on.rectangle.angled"
        case .chat:      return "bubble.left.and.bubble.right.fill"
        case .account:   return "person.crop.circle.fill"
        }
    }
}

// MARK: - 7. PatchGuideModal (unchanged)
struct PatchGuideModal: View {
    @Binding var isPresented: Bool
    private let guideSteps: [(String, String)] = [
        ("1. Mở Tab", "Vào tab, bấm nút + và chọn Tạo mới."),
        ("2. Nhập Thông Tin", "Nhập tên dự án và bundle identifier của ứng dụng đích. Có thể đặt mật khẩu."),
        ("3. Tạo Workspace", "Bấm Xong để tạo dự án và workspace có thể chỉnh sửa trong Tệp → Workspace → Patches."),
        ("4. Đặt File Thay Thế", "Tạo đúng cây đường dẫn đích rồi đặt file thay thế vào vị trí tương ứng bên trong folder bundle."),
        ("5. Áp Dụng", "Bấm Áp Dụng để đồng bộ workspace vào gói .3105 đã mã hóa và ghi vào container ứng dụng."),
        ("6. Khôi Phục", "Bấm Khôi phục file gốc để trả lại trạng thái ban đầu trước khi áp dụng."),
        ("Lưu Ý Quan Trọng", "Đóng ứng dụng đích trong lúc áp dụng. Không đổi tên folder bundle. Chỉ dùng với ứng dụng thuộc sở hữu của bạn.")
    ]
    var body: some View {
        ZStack {
            Color.black.opacity(0.7).ignoresSafeArea()
                .onTapGesture { withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { isPresented = false } }
            VStack(spacing: 0) {
                HStack {
                    HStack(spacing: 10) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .foregroundColor(Color(red: 0.18, green: 0.52, blue: 1.0))
                            .font(.system(size: 18, weight: .semibold))
                        Text("Hướng Dẫn")
                            .font(.system(size: 18, weight: .bold)).foregroundColor(.white)
                    }
                    Spacer()
                    Button {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { isPresented = false }
                    } label: {
                        ZStack {
                            Circle().fill(Color.white.opacity(0.1)).frame(width: 30, height: 30)
                            Text("×").font(.system(size: 20, weight: .medium)).foregroundColor(.white)
                        }
                    }
                }
                .padding(.horizontal, 20).padding(.top, 20).padding(.bottom, 14)
                Divider().background(Color.white.opacity(0.08))
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 12) {
                        ForEach(Array(guideSteps.enumerated()), id: \.offset) { idx, step in
                            HStack(alignment: .top, spacing: 14) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(idx == guideSteps.count - 1
                                              ? Color.orange.opacity(0.18)
                                              : Color(red: 0.18, green: 0.52, blue: 1.0).opacity(0.15))
                                        .frame(width: 30, height: 30)
                                    Image(systemName: idx == guideSteps.count - 1
                                          ? "exclamationmark.triangle.fill" : "checkmark.circle")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundColor(idx == guideSteps.count - 1
                                                         ? .orange
                                                         : Color(red: 0.18, green: 0.52, blue: 1.0))
                                }
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(step.0).font(.system(size: 13, weight: .bold)).foregroundColor(.white)
                                    Text(step.1).font(.system(size: 12))
                                        .foregroundColor(Color(white: 0.65))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .padding(12)
                            .background(Color(red: 0.10, green: 0.12, blue: 0.18).opacity(0.7))
                            .cornerRadius(12)
                            .overlay(RoundedRectangle(cornerRadius: 12)
                                .stroke(Color.clear, lineWidth: 0))
                        }
                    }
                    .padding(16)
                }
            }
            .background(ZStack {
                Color(red: 0.06, green: 0.07, blue: 0.11)
                GridBackgroundView(spacing: 22, lineColor: Color.white.opacity(0.03))
            })
            .cornerRadius(24)
            .overlay(RoundedRectangle(cornerRadius: 24)
                .stroke(Color.clear, lineWidth: 0))
            .shadow(color: Color(red: 0.18, green: 0.52, blue: 1.0).opacity(0.18), radius: 30)
            .padding(.horizontal, 16).padding(.vertical, 40)
            .frame(maxHeight: UIScreen.main.bounds.height * 0.75)
        }
    }
}

// MARK: - Login moonbeam
/// Lightweight diagonal light streak used only inside the license-key panel.
private struct LoginMoonbeam: View {
    let offset: CGFloat
    let accent: Color
    let enabled: Bool

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Rectangle()
                    .fill(
                        LinearGradient(
                            colors: [
                                .clear,
                                Color.white.opacity(0.025),
                                Color.white.opacity(0.18),
                                accent.opacity(0.24),
                                Color.white.opacity(0.045),
                                .clear
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(
                        width: max(proxy.size.height * 1.45, 280),
                        height: max(2.0, proxy.size.height * 0.018)
                    )
                    .blur(radius: 5)
                    .rotationEffect(.degrees(-24))
                    .position(
                        x: proxy.size.width * (0.5 + offset),
                        y: proxy.size.height * 0.50
                    )

                Rectangle()
                    .fill(
                        LinearGradient(
                            colors: [
                                .clear,
                                Color.white.opacity(0.10),
                                Color.white.opacity(0.72),
                                Color.white.opacity(0.10),
                                .clear
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(
                        width: max(proxy.size.height * 0.90, 190),
                        height: 1.1
                    )
                    .rotationEffect(.degrees(-24))
                    .position(
                        x: proxy.size.width * (0.5 + offset),
                        y: proxy.size.height * 0.50
                    )
                    .opacity(enabled ? 1 : 0.18)
            }
        }
    }
}

// MARK: - 10. AutoPatchEngine (REQ 2 — continuous, tab-change & tap triggered)
@MainActor
final class AutoPatchEngine: ObservableObject {
    static let shared = AutoPatchEngine()

    @Published private(set) var isRunning = false
    @Published private(set) var hasCompleted = false
    @Published private(set) var completedCount = 0
    @Published private(set) var failedCount = 0
    @Published private(set) var totalCount = 0

    private init() {}

    private var fetcher = OnlineFileFetcher()
    private weak var store: PatchProjectStore?
    private var fetchedFiles: [OnlineFileItem] = []

    func configure(store: PatchProjectStore) {
        self.store = store
        // A new PatchProjectsView owns a new store. The manifest can be reused,
        // but the import target must always be the current view's store.
    }

    func trigger() {
        guard !isRunning else { return }
        Task { @MainActor [weak self] in
            await self?.run()
        }
    }

    private func run() async {
        guard let store, !isRunning else { return }

        isRunning = true
        hasCompleted = false
        completedCount = 0
        failedCount = 0
        totalCount = 0
        defer { isRunning = false }

        // Always refresh the server manifest. Keeping a permanent in-memory
        // manifest caused newly uploaded/public patches to remain invisible
        // until the application was relaunched. Local packages are still reused
        // by preloadAllPatches(), so refreshing the manifest does not redownload
        // packages that are already installed.
        await fetcher.fetchServerFiles()
        fetchedFiles = fetcher.onlineFiles

        totalCount = fetchedFiles.count
        guard !fetchedFiles.isEmpty else {
            hasCompleted = true
            return
        }

        _ = await fetcher.preloadAllPatches(
            files: fetchedFiles,
            store: store,
            progress: { [weak self] completed, _, failed, _ in
                guard let self else { return }
                self.completedCount = completed
                self.failedCount = failed
            },
            itemResult: { _, _ in }
        )

        store.reload()
        hasCompleted = true
    }

}

// MARK: - 11. DashboardView
// REQ 1: Settings moved to the main navigation bar
// REQ 2: Banner top-RIGHT; tap-anywhere trigger
// REQ 5: GlobalBackground applied
// REQ 6: no "3105" / "About 3105" / "patch" text in UI labels
private struct DashboardView: View {
    @ObservedObject var authManager: KeyAuthManager
    @EnvironmentObject private var appState: AppState
    @StateObject private var patchStore = PatchProjectStore()
    @StateObject private var patchState = PatchToggleStore()
    @State private var selectedApp: PatchAppGroup?
    @State private var selectedPatch: PatchLibraryItem?
    @State private var showAppPicker = false
    @State private var showKeyEditor = false
    @State private var newKey = ""
    @State private var keyVisible = false
    @State private var copied = false

    private var groups: [PatchAppGroup] {
        PatchAppGrouping.makeGroups(from: patchStore.items)
    }

    private var selectedPatches: [PatchLibraryItem] {
        guard let selectedApp else { return [] }
        return selectedApp.items
    }

    var body: some View {
        FeatureNoticeOverlay {
            ZStack {
                GlobalBackground()

                ScrollView(showsIndicators: false) {
                VStack(spacing: 14) {
                    deviceHeader
                    patchWorkspace
                    Spacer(minLength: 82)
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
            }

                keyBar
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
        }
        .sheet(isPresented: $showAppPicker) {
            appPicker
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showKeyEditor) {
            keyEditor
                .presentationDetents([.height(280)])
                .presentationDragIndicator(.visible)
        }
        .task {
            patchStore.reload()
            await RuntimeContentService.shared.refreshPatchRuntimeConfig()
            AutoPatchEngine.shared.configure(store: patchStore)
            AutoPatchEngine.shared.trigger()
            if selectedApp == nil { selectedApp = groups.first(where: { !$0.items.isEmpty }) }
        }
    }

    private var deviceHeader: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("THIẾT BỊ")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.48))
                Text(AppInfo.displayMachineName)
                    .font(.system(size: 22, weight: .black, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            infoPill(title: "iOS", value: AppInfo.osVersion)
            infoPill(title: "TƯƠNG THÍCH", value: appState.isSupported ? "OK" : "NO",
                     accent: appState.isSupported ? .green : .red)
        }
        .padding(15)
        .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(AppTheme.accent.opacity(0.24), lineWidth: 1))
    }

    private func infoPill(title: String, value: String, accent: Color = AppTheme.accent) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 8, weight: .bold, design: .rounded)).foregroundStyle(.white.opacity(0.42))
            Text(value).font(.system(size: 11, weight: .black, design: .rounded)).foregroundStyle(accent)
        }
        .frame(minWidth: 55, alignment: .leading)
    }

    private var patchWorkspace: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                showAppPicker = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "square.grid.2x2.fill")
                        .foregroundStyle(AppTheme.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("APP PATCH")
                            .font(.system(size: 9, weight: .black, design: .rounded))
                            .foregroundStyle(.white.opacity(0.45))
                        Text(selectedApp?.name ?? "Chọn ứng dụng")
                            .font(.system(size: 15, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                    }
                    Spacer()
                    Image(systemName: "chevron.down")
                        .foregroundStyle(.white.opacity(0.55))
                }
                .padding(.horizontal, 14)
                .frame(height: 58)
                .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.12), lineWidth: 0.8))
            }
            .buttonStyle(.plain)

            if let selectedPatch {
                patchActionCard(selectedPatch)
            } else if selectedApp != nil {
                Text("Chọn Patch bên dưới để thực thi.")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.48))
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 26)
            }

            if selectedApp != nil {
                patchList
            }
        }
        .padding(14)
        .background(Color.black.opacity(0.18), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(Color.white.opacity(0.09), lineWidth: 0.8))
    }

    private var patchList: some View {
        VStack(spacing: 7) {
            ForEach(selectedPatches) { item in
                Button {
                    selectedPatch = item
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: item.isLocked ? "lock.fill" : "bolt.fill")
                            .foregroundStyle(item.isLocked ? .orange : AppTheme.accent)
                        Text(PatchAppGrouping.displayName(for: item))
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Spacer()
                        if patchState.isEnabled(item) { Text("ON").foregroundStyle(.green).font(.system(size: 9, weight: .black)) }
                        Image(systemName: selectedPatch?.id == item.id ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selectedPatch?.id == item.id ? AppTheme.accent : .white.opacity(0.25))
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 46)
                    .background(Color.white.opacity(selectedPatch?.id == item.id ? 0.08 : 0.035), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func patchActionCard(_ item: PatchLibraryItem) -> some View {
        let enabled = patchState.isEnabled(item)
        let busy = patchState.isBusy(item)
        return VStack(spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(PatchAppGrouping.displayName(for: item))
                        .font(.system(size: 17, weight: .black, design: .rounded))
                        .foregroundStyle(.white)
                    Text(enabled ? "Patch đang hoạt động" : (item.isLocked ? "Patch bị khóa" : "Sẵn sàng thực thi"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(enabled ? .green : .white.opacity(0.45))
                }
                Spacer()
            }

            Button {
                patchState.setEnabled(!enabled, for: item)
            } label: {
                HStack {
                    Image(systemName: busy ? "hourglass" : (enabled ? "stop.fill" : "bolt.fill"))
                    Text(busy ? "ĐANG XỬ LÝ…" : (enabled ? "TẮT PATCH" : "THỰC THI PATCH"))
                        .font(.system(size: 13, weight: .black, design: .rounded))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background((enabled ? Color.red : AppTheme.accent).opacity(item.isLocked ? 0.25 : 0.88), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(item.isLocked || busy)

            if let category = PatchDisplayNameStore.metadata(for: item)?.category, ["AIM", "HOLO", "MOD"].contains(category.uppercased()) {
                Text("AIM HOLO MOD • \(category.uppercased())")
                    .font(.system(size: 9, weight: .black, design: .rounded))
                    .foregroundStyle(AppTheme.accent)
            }
        }
        .padding(14)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 17, style: .continuous))
    }

    private var appPicker: some View {
        NavigationStack {
            ZStack { GlobalBackground()
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(groups.filter { !$0.items.isEmpty }) { group in
                            Button {
                                selectedApp = group
                                selectedPatch = group.items.first
                                showAppPicker = false
                            } label: {
                                HStack {
                                    Image(systemName: "app.fill").foregroundStyle(AppTheme.accent)
                                    Text(group.name).font(.system(size: 14, weight: .bold, design: .rounded)).foregroundStyle(.white)
                                    Spacer()
                                    Text("\(group.items.count)").font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.45))
                                }
                                .padding(14)
                                .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(16)
                }
            }
            .navigationTitle("Chọn ứng dụng")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var keyBar: some View {
        HStack(spacing: 8) {
            Button { showKeyEditor = true } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(keyVisible ? authManager.savedKey : String(repeating: "●", count: min(max(authManager.savedKey.count, 1), 18)))
                        .font(.system(size: 11, weight: .black, design: .monospaced))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(authManager.keyLifetime ? "Vĩnh viễn" : (authManager.keyExpiry.isEmpty ? "Không giới hạn" : authManager.keyExpiry))
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.green)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)

            Button {
                UIPasteboard.general.string = authManager.savedKey
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
            }
            .disabled(authManager.savedKey.isEmpty)
            .foregroundStyle(copied ? .green : .white)

            Button { keyVisible.toggle() } label: {
                Image(systemName: keyVisible ? "eye.fill" : "eye.slash.fill")
            }
            .foregroundStyle(.white)

            Button { showKeyEditor = true } label: {
                Image(systemName: "arrow.triangle.2.circlepath")
            }
            .foregroundStyle(AppTheme.accent)
        }
        .padding(.horizontal, 13)
        .frame(height: 58)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(AppTheme.accent.opacity(0.32), lineWidth: 1))
        .shadow(color: .black.opacity(0.25), radius: 16, y: 7)
    }

    private var keyEditor: some View {
        NavigationStack {
            Form {
                Section("Key hiện tại") { Text(authManager.savedKey).font(.system(.body, design: .monospaced)) }
                Section("Đổi key") {
                    TextField("Nhập key mới", text: $newKey).textInputAutocapitalization(.characters).autocorrectionDisabled()
                    Button("Xác thực key mới") {
                        let value = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !value.isEmpty else { return }
                        showKeyEditor = false
                        authManager.verifyKey(inputKey: value)
                    }
                }
                Section {
                    Button("Đăng xuất", role: .destructive) {
                        showKeyEditor = false
                        authManager.logout()
                    }
                }
            }
            .navigationTitle("Quản lý Key")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { newKey = "" }
        }
    }
}

// MARK: - Lightweight app re-entry animation
private struct AppReentryAnimationView: View {
    @ObservedObject private var appearance = AppearanceSettings.shared
    @State private var sweep = false

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black.opacity(0.10)
                    .ignoresSafeArea()

                Rectangle()
                    .fill(
                        LinearGradient(
                            colors: [
                                .clear,
                                appearance.resolvedBorderColor.opacity(0.10),
                                appearance.resolvedBorderColor.opacity(0.72),
                                appearance.resolvedBorderColor.opacity(0.10),
                                .clear
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: proxy.size.width * 0.72, height: 2)
                    .rotationEffect(.degrees(-8))
                    .offset(x: sweep ? proxy.size.width * 0.95 : -proxy.size.width * 0.95)
                    .blur(radius: 0.5)

                Circle()
                    .stroke(Color.clear, lineWidth: 0)
                    .frame(width: min(proxy.size.width, proxy.size.height) * 0.34)
                    .scaleEffect(sweep ? 1.20 : 0.82)
                    .opacity(sweep ? 0 : 0.9)
            }
            .allowsHitTesting(false)
            .onAppear {
                let duration = max(0.16, 0.40 * appearance.animationDurationMultiplier)
                withAnimation(.easeOut(duration: duration)) { sweep = true }
            }
        }
        .ignoresSafeArea()
    }
}

// MARK: - Shared futuristic page chrome
private struct TechPageChrome<Content: View>: View {
    @ObservedObject private var appearance = AppearanceSettings.shared
    @ViewBuilder let content: () -> Content

    var body: some View {
        ZStack {
            content()
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.clear, lineWidth: 0)
                .padding(5)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .top) {
            Rectangle()
                .fill(appearance.resolvedBorderColor.opacity(0.82))
                .frame(width: 88, height: 1.5)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(appearance.resolvedBorderColor.opacity(0.64))
                .frame(width: 88, height: 1.5)
                .allowsHitTesting(false)
        }
        .transition(
            appearance.animationsEnabled
                ? .asymmetric(
                    insertion: .opacity.combined(with: .move(edge: .trailing)),
                    removal: .opacity.combined(with: .move(edge: .leading))
                )
                : .identity
        )
    }
}

// MARK: - Shared futuristic surfaces
struct TechSurface<Content: View>: View {
    @ObservedObject private var appearance = AppearanceSettings.shared
    let cornerRadius: CGFloat
    @ViewBuilder let content: () -> Content

    init(cornerRadius: CGFloat = 18, @ViewBuilder content: @escaping () -> Content) {
        self.cornerRadius = cornerRadius
        self.content = content
    }

    var body: some View {
        content()
            .padding(16)
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .opacity(min(max(appearance.dynamicOpacity, 0.05), 1))
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .techBorder(enabled: appearance.technologyBorderEnabled,
                        color: appearance.resolvedBorderColor,
                        cornerRadius: cornerRadius,
                        width: max(appearance.cardBorderWidth, 1))
    }
}

private struct LicenseActivationTransitionView: View {
    @ObservedObject private var appearance = AppearanceSettings.shared
    @State private var pulse = false
    @State private var sweep = false
    @State private var coreScale = 0.35

    private var duration: Double {
        max(0.22, 0.72 * appearance.animationDurationMultiplier)
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.88).ignoresSafeArea()
            GeometryReader { proxy in
                let center = CGPoint(x: proxy.size.width / 2, y: proxy.size.height / 2)

                Circle()
                    .stroke(Color.clear, lineWidth: 0)
                    .frame(width: min(proxy.size.width, proxy.size.height) * 0.72,
                           height: min(proxy.size.width, proxy.size.height) * 0.72)
                    .scaleEffect(pulse ? 1.22 : 0.58)
                    .opacity(pulse ? 0 : 1)
                    .position(center)

                Circle()
                    .fill(RadialGradient(colors: [appearance.resolvedBorderColor.opacity(0.92), .clear],
                                         center: .center, startRadius: 1, endRadius: 120))
                    .frame(width: 240, height: 240)
                    .scaleEffect(coreScale)
                    .position(center)

                Rectangle()
                    .fill(LinearGradient(colors: [.clear, appearance.resolvedBorderColor, .clear],
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(height: 2)
                    .shadow(color: appearance.resolvedBorderColor, radius: 14)
                    .offset(y: sweep ? proxy.size.height * 0.45 : -proxy.size.height * 0.45)

                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(Color.clear, lineWidth: 0)
                    .frame(width: min(proxy.size.width * 0.72, 520), height: 170)
                    .rotation3DEffect(.degrees(sweep ? 0 : 18), axis: (x: 1, y: 0, z: 0))
                    .scaleEffect(sweep ? 1.04 : 0.86)
                    .opacity(sweep ? 0 : 1)
                    .position(center)
            }

            VStack(spacing: 8) {
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 34, weight: .bold))
                    .foregroundStyle(appearance.resolvedBorderColor)
                    .shadow(color: appearance.resolvedBorderColor.opacity(0.8), radius: 14)
                Text("KEY ĐÃ XÁC THỰC")
                    .font(.system(size: 13, weight: .bold, design: .monospaced))
                    .tracking(1.6)
                    .foregroundStyle(.white)
            }
        }
        .onAppear {
            guard appearance.animationsEnabled else { return }
            withAnimation(.easeOut(duration: duration)) { pulse = true }
            withAnimation(.easeInOut(duration: duration * 0.9)) { sweep = true }
            withAnimation(.spring(response: duration * 0.72, dampingFraction: 0.72)) { coreScale = 1.0 }
        }
    }
}

// MARK: - 12. GridBackgroundView
struct GridBackgroundView: View {
    var spacing:   CGFloat = 25
    var lineWidth: CGFloat = 1
    var lineColor: Color   = Color.white.opacity(0.04)
    var body: some View {
        GeometryReader { g in
            Path { path in
                for x in stride(from: 0, through: g.size.width,  by: spacing) {
                    path.move(to: CGPoint(x: x, y: 0)); path.addLine(to: CGPoint(x: x, y: g.size.height))
                }
                for y in stride(from: 0, through: g.size.height, by: spacing) {
                    path.move(to: CGPoint(x: 0, y: y)); path.addLine(to: CGPoint(x: g.size.width, y: y))
                }
            }
            .stroke(Color.clear, lineWidth: 0)
        }
    }
}
