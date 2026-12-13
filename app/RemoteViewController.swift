import UIKit
import WebKit
import AVFoundation
import MediaPlayer

/// 原生遥控器：整个界面还是那张网页（和手机 Safari 里看到的完全一样），
/// 但「输入框 + 键盘」换成原生的，原因有两条，都只有原生能解：
///   1. Safari 只允许在真实触摸的事件栈里 focus，电视上点输入框属于网络事件，
///      聚焦会被静默忽略 —— 所以网页版永远要先在手机上补点一下；
///      原生 becomeFirstResponder() 没有这个限制，可以跟电视同步弹。
///   2. 网页输入框在 iOS 上必然带一条「表单辅助栏」(^ v ✓)，网页层关不掉；
///      原生 UITextField 只要 inputAccessoryView 返回 nil 就彻底没有。
/// 输入条是浮在 webView 上的独立视图，键盘弹起时只抬高自己，webView 尺寸不动，
/// 所以下面的遥控器 UI 一个像素都不会被挤。
final class RemoteViewController: UIViewController, UITextFieldDelegate {

    private static let serverKey = "aerial.server"
    private static let listKey = "aerial.serverList"      // 历史可用地址，新地址插最前
    private static let defaultServer = "http://aerial.local:8899/"

    private var webView: WKWebView!
    private var bar: UIView!
    private var field: RemoteTextField!
    private var barBottom: NSLayoutConstraint!
    private var barVisible = false

    private var pollTimer: Timer?
    private var offStreak = 0
    private var lastSent: String?
    private var debounce: Timer?

    private var errorBox: UIStackView!
    /// 加载失败后的自动重试定时器：换网后 mDNS 广播要等几秒，别让用户干等黑屏
    private var retryTimer: Timer?
    private var errorLabel: UILabel!

    // MARK: - 手机音量键 → 电视音量
    // 原理：iOS 的音量键不产生任何事件，只会改当前音频会话的音量。
    // 所以把会话设成 .playback 并挂一个静音循环播放器占住会话，
    // KVO 监听 outputVolume 的变化来“听出”按键方向，然后：
    //   1. 用隐藏 MPVolumeView 把手机音量拴回中间值（手机音量从此不动）；
    //   2. 把电视音量 ±5 发给服务端；
    //   3. evaluateJavaScript 同步网页滑条。
    // 退到后台时释放会话，手机音量键恢复控制手机。
    private var volumeView: MPVolumeView!
    private var volumeSlider: UISlider?
    private var silencePlayer: AVAudioPlayer?
    private var volKvoStarted = false
    private var volKvoCtx = 0
    private var lastPhoneVol: Float = -1
    private var tvVol = -1                    // 电视当前音量，靠 /api/ime 轮询跟踪
    private var volSeq = 0
    private let volBaseline: Float = 0.5      // 手机音量固定拴在这里
    private var volSyncWork: DispatchWorkItem?
    private var appActive = true

    // MARK: - 灵动岛实时活动
    // 会话真值：网页加载成功 = 遥控活着 → 灵动岛「运行中」；加载失败/断连 → 移除。
    private var pageAlive = false
    private var pollFailStreak = 0      // 连续轮询失败次数；电视服务断了就把灵动岛撤下

    // MARK: - 空中鼠标
    // 姿态 → 光标位移放在原生（WKWebView 的 deviceorientation 不可靠），见 AirMouse.swift
    private let airMouse = AirMouse()

    // MARK: - 触感
    // 网页里的 navigator.vibrate 在 WKWebView 里不存在（iOS 从来没实现过 Vibration API），
    // 所以页面把「该震了」这件事通过 messageHandlers.haptic 丢给这里，由原生真的震。
    private let hapticLight  = UIImpactFeedbackGenerator(style: .light)
    private let hapticMedium = UIImpactFeedbackGenerator(style: .medium)
    private let hapticHeavy  = UIImpactFeedbackGenerator(style: .heavy)
    private let hapticRigid  = UIImpactFeedbackGenerator(style: .rigid)
    private let hapticSoft   = UIImpactFeedbackGenerator(style: .soft)
    private let hapticNotify = UINotificationFeedbackGenerator()

    private var serverBase: String {
        var s = (UserDefaults.standard.string(forKey: Self.serverKey) ?? Self.defaultServer)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { s = Self.defaultServer }
        if !s.lowercased().hasPrefix("http") { s = "http://" + s }
        if !s.hasSuffix("/") { s += "/" }
        return s
    }

    // MARK: - 多地址轮询
    // 校园网挡 mDNS 时 aerial.local 解析不了，但 IP 直连是通的；家里反过来可能 IP 会变。
    // 所以把「用户设置的主地址 + 历史用过的地址 + 默认地址」排成一个候选表：
    // 当前那个连不上就自动换下一个试（每 4 秒一跳），哪个真的打开了就把哪个记到历史最前。
    // 学校填过一次 IP、家里也连过一次之后，两地来回就完全不用手动切了。
    private var failIdx = 0

    private var candidates: [String] {
        var out: [String] = []
        var seen = Set<String>()
        func norm(_ raw: String) -> String {
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.isEmpty { return "" }
            if !s.lowercased().hasPrefix("http") { s = "http://" + s }
            if !s.hasSuffix("/") { s += "/" }
            return s
        }
        for raw in [UserDefaults.standard.string(forKey: Self.serverKey) ?? "",
                    Self.defaultServer]
                   + (UserDefaults.standard.stringArray(forKey: Self.listKey) ?? []) {
            let s = norm(raw)
            if !s.isEmpty && !seen.contains(s) { seen.insert(s); out.append(s) }
        }
        return out.isEmpty ? [Self.defaultServer] : out
    }

    /// 当前正在尝试的地址
    private var activeBase: String {
        let cs = candidates
        return cs[min(failIdx, cs.count - 1)]
    }

    /// 加载成功后把这个地址记进历史（最前、去重、最多 5 个），下次优先试它
    private func rememberGood(_ base: String) {
        var list = (UserDefaults.standard.stringArray(forKey: Self.listKey) ?? [])
            .filter { $0 != base }
        list.insert(base, at: 0)
        if list.count > 5 { list = Array(list.prefix(5)) }
        UserDefaults.standard.set(list, forKey: Self.listKey)
    }

    // MARK: - 生命周期

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        setupWebView()
        setupBar()
        setupErrorBox()
        prepareHaptics()
        airMouse.setServerBase(activeBase)

        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(keyboardWillChange(_:)),
                       name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        nc.addObserver(self, selector: #selector(keyboardWillHide(_:)),
                       name: UIResponder.keyboardWillHideNotification, object: nil)

        load()
        startPolling()
    }

    deinit {
        retryTimer?.invalidate()
        pollTimer?.invalidate()
        if #available(iOS 16.2, *) { ActivityManager.shared.end() }
        if volKvoStarted {
            AVAudioSession.sharedInstance().removeObserver(
                self, forKeyPath: "outputVolume", context: &volKvoCtx)
        }
        // 消息处理器是被 userContentController 强引用的，不解绑会和自己形成循环
        webView?.configuration.userContentController
            .removeScriptMessageHandler(forName: "haptic")
        webView?.configuration.userContentController
            .removeScriptMessageHandler(forName: "motion")
        NotificationCenter.default.removeObserver(self)
    }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        setupVolumeKeys()
    }

    // MARK: - 音量键接管

    private func setupVolumeKeys() {
        guard volumeView == nil else { return }
        // MPVolumeView 不能 isHidden，只把它扔到屏幕外
        volumeView = MPVolumeView(frame: CGRect(x: -120, y: -120, width: 1, height: 1))
        view.addSubview(volumeView)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.volumeSlider = self?.volumeView.subviews.compactMap { $0 as? UISlider }.first
        }
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(volAppState),
                       name: UIApplication.didBecomeActiveNotification, object: nil)
        nc.addObserver(self, selector: #selector(volAppState),
                       name: UIApplication.willResignActiveNotification, object: nil)
        volAppState()
    }

    @objc private func volAppState() {
        appActive = UIApplication.shared.applicationState == .active
        // 前后台都占住音频会话 + 静音流：退到后台靠它保活，遥控不中断，
        // 灵动岛上的「运行中」才一直为真（用户划掉 App 才真正结束会话）。
        // 音量键接管（KVO）照常只在前台生效，后台按音量键走手机自己的音量。
        startVolumeCapture()
    }

    private func startVolumeCapture() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, options: [.mixWithOthers])
        try? session.setActive(true)
        if silencePlayer == nil {
            silencePlayer = Self.silentLoopPlayer()
            silencePlayer?.numberOfLoops = -1
            silencePlayer?.volume = 0.01     // 人耳听不见，但足以占住“正在播放”状态
        }
        if !(silencePlayer?.isPlaying ?? false) { silencePlayer?.play() }
        if !volKvoStarted {
            session.addObserver(self, forKeyPath: "outputVolume",
                                options: [.new], context: &volKvoCtx)
            volKvoStarted = true
        }
        // 手机音量拴在中间：上下都留出按键余地，永远不会卡在边界
        DispatchQueue.main.async { [weak self] in
            self?.volumeSlider?.value = self?.volBaseline ?? 0.5
        }
        lastPhoneVol = volBaseline
        refreshTVVolume()
    }

    private func stopVolumeCapture() {
        if volKvoStarted {
            AVAudioSession.sharedInstance().removeObserver(
                self, forKeyPath: "outputVolume", context: &volKvoCtx)
            volKvoStarted = false
        }
        silencePlayer?.pause()
        try? AVAudioSession.sharedInstance()
            .setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// 内存里现造一秒静音 WAV，不用往包里塞音频文件
    private static func silentLoopPlayer() -> AVAudioPlayer? {
        let sr = 44100
        let samples = sr
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        u32(0x46464952); u32(UInt32(36 + samples * 2)); u32(0x45564157)
        u32(0x20746D66); u32(16); u16(1); u16(1)
        u32(UInt32(sr)); u32(UInt32(sr * 2)); u16(2); u16(16)
        u32(0x61746164); u32(UInt32(samples * 2))
        d.append(contentsOf: [UInt8](repeating: 0, count: samples * 2))
        return try? AVAudioPlayer(data: d)
    }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                               change: [NSKeyValueChangeKey: Any]?,
                               context: UnsafeMutableRawPointer?) {
        guard context == &volKvoCtx, keyPath == "outputVolume" else {
            super.observeValue(forKeyPath: keyPath, of: object,
                               change: change, context: context)
            return
        }
        let newV = (change?[.newKey] as? Float) ?? AVAudioSession.sharedInstance().outputVolume
        handlePhoneVolumeChange(newV)
    }

    private func handlePhoneVolumeChange(_ newV: Float) {
        // 手机音量被我们拴在 0.5：读到 0.5 就是「拴回去」的回声，不是按键。
        // （以前用 0.5 秒的抑制窗口，长按时按键会被当成回声吞掉 —— 卡顿的真凶）
        if abs(newV - volBaseline) < 0.001 {
            lastPhoneVol = volBaseline
            return
        }
        guard appActive else { lastPhoneVol = newV; return }
        let dir: Int = newV > volBaseline ? 1 : -1
        lastPhoneVol = volBaseline
        DispatchQueue.main.async { [weak self] in
            self?.volumeSlider?.value = self?.volBaseline ?? 0.5     // 手机音量拴回中间值
        }
        // 电视音量本地立刻推进，不等网络回执 —— 长按才是连续丝滑的
        let base = tvVol < 0 ? 50 : tvVol
        let target = max(0, min(100, base + dir * 2))
        tvVol = target
        syncSlider(target)
        sendTVVolume(target, verify: false)
        // 松手 450ms 后校准一次真值（管道丢发 / 延迟在这一发补回来）
        volSyncWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self = self, self.tvVol >= 0 else { return }
            self.sendTVVolume(self.tvVol, verify: true)
        }
        volSyncWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: w)
    }

    private func sendTVVolume(_ v: Int, verify: Bool) {
        guard let url = URL(string: activeBase + "api/volume") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["value": v, "verify": verify])
        req.timeoutInterval = 5
        volSeq += 1
        let seq = volSeq
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            guard let self = self, verify, seq == self.volSeq,
                  let data = data,
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let vol = obj["vol"] as? Int else { return }
            DispatchQueue.main.async {
                self.tvVol = vol
                self.syncSlider(vol)
            }
        }.resume()
    }

    private func refreshTVVolume() {
        guard let url = URL(string: activeBase + "api/volume") else { return }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let self = self, let data = data,
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let vol = obj["vol"] as? Int else { return }
            DispatchQueue.main.async { self.tvVol = vol }
        }.resume()
    }

    private func syncSlider(_ v: Int) {
        webView.evaluateJavaScript("window.__tvVolPaint && __tvVolPaint(\(v))",
                                   completionHandler: nil)
    }

    // MARK: - 界面

    private func setupWebView() {
        let conf = WKWebViewConfiguration()
        conf.allowsInlineMediaPlayback = true
        conf.allowsPictureInPictureMediaPlayback = true
        conf.mediaTypesRequiringUserActionForPlayback = []

        // 网页 → 原生：haptic 通道；motion 通道（空中鼠标的姿态）
        let ucc = WKUserContentController()
        ucc.add(self, name: "haptic")
        ucc.add(self, name: "motion")
        conf.userContentController = ucc

        let wv = WKWebView(frame: .zero, configuration: conf)
        wv.backgroundColor = .black
        wv.isOpaque = false
        wv.navigationDelegate = self
        wv.allowsBackForwardNavigationGestures = false
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        wv.scrollView.bounces = false
        wv.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(wv)
        NSLayoutConstraint.activate([
            wv.topAnchor.constraint(equalTo: view.topAnchor),
            wv.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            wv.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        webView = wv

        // 两指长按 1.2s：改服务器地址（不影响页面的单指操作）
        let lp = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        lp.numberOfTouchesRequired = 2
        lp.minimumPressDuration = 1.2
        lp.delegate = self
        wv.addGestureRecognizer(lp)
    }

    private func setupBar() {
        bar = UIView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.backgroundColor = UIColor(white: 0.15, alpha: 0.97)
        bar.layer.cornerRadius = 22
        bar.layer.cornerCurve = .continuous
        bar.layer.shadowColor = UIColor.black.cgColor
        bar.layer.shadowOpacity = 0.55
        bar.layer.shadowRadius = 20
        bar.layer.shadowOffset = CGSize(width: 0, height: 10)
        bar.alpha = 0
        bar.isHidden = true
        view.addSubview(bar)

        field = RemoteTextField()
        field.translatesAutoresizingMaskIntoConstraints = false
        field.backgroundColor = .clear
        field.textColor = .white
        field.tintColor = UIColor(red: 0.04, green: 0.52, blue: 1.0, alpha: 1.0)
        field.font = UIFont.systemFont(ofSize: 17)
        field.returnKeyType = .send
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.autocapitalizationType = .none
        field.clearButtonMode = .whileEditing
        field.delegate = self
        field.addTarget(self, action: #selector(textChanged), for: .editingChanged)
        bar.addSubview(field)

        barBottom = bar.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -80)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            bar.heightAnchor.constraint(equalToConstant: 48),
            barBottom,
            field.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 18),
            field.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -18),
            field.topAnchor.constraint(equalTo: bar.topAnchor),
            field.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
        ])
    }

    private func setupErrorBox() {
        errorLabel = UILabel()
        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        errorLabel.textColor = UIColor(white: 0.75, alpha: 1)
        errorLabel.font = UIFont.systemFont(ofSize: 15)
        errorLabel.numberOfLines = 0
        errorLabel.textAlignment = .center

        let btn = UIButton(type: .system)
        btn.setTitle("更改服务器地址", for: .normal)
        btn.titleLabel?.font = UIFont.systemFont(ofSize: 16, weight: .semibold)
        btn.addTarget(self, action: #selector(editServer), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [errorLabel, btn])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .vertical
        stack.spacing = 16
        stack.alignment = .center
        stack.isHidden = true
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -32),
        ])
        errorBox = stack
    }

    // MARK: - 触感

    fileprivate func prepareHaptics() {
        hapticLight.prepare(); hapticMedium.prepare(); hapticHeavy.prepare()
        hapticRigid.prepare(); hapticSoft.prepare(); hapticNotify.prepare()
    }

    /// 网页里 haptic('light'|'medium'|'heavy'|'rigid'|'soft') 的落点
    fileprivate func fireHaptic(_ kind: String) {
        switch kind {
        case "heavy":   hapticHeavy.impactOccurred()
        case "medium":  hapticMedium.impactOccurred()
        case "rigid":   hapticRigid.impactOccurred()
        case "soft":    hapticSoft.impactOccurred()
        case "success": hapticNotify.notificationOccurred(.success)
        case "warning": hapticNotify.notificationOccurred(.warning)
        case "error":   hapticNotify.notificationOccurred(.error)
        default:        hapticLight.impactOccurred()
        }
        prepareHaptics()          // 震完立刻预热，下一次点下去才跟手
    }

    // MARK: - 加载

    private func load() {
        guard let url = URL(string: activeBase + "?native=1") else { return }
        // 注意：这里不隐藏 errorBox —— 自动重试期间要让它一直挂着，
        // 只有真正加载成功（didFinish）才收起来，否则用户会以为卡死又黑了
        airMouse.setServerBase(activeBase)
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        webView.load(req)
    }

    // MARK: - 输入条

    private func showBar() {
        guard !barVisible else { return }
        barVisible = true
        lastSent = nil
        field.text = ""
        bar.isHidden = false
        view.bringSubviewToFront(bar)
        UIView.animate(withDuration: 0.16) { self.bar.alpha = 1 }
        // 原生不受「必须用户手势」限制，这一句就会把键盘顶出来
        field.becomeFirstResponder()
    }

    private func hideBar() {
        guard barVisible else { return }
        barVisible = false
        field.resignFirstResponder()
        UIView.animate(withDuration: 0.16, animations: { self.bar.alpha = 0 }) { _ in
            if !self.barVisible { self.bar.isHidden = true }
        }
    }

    @objc private func keyboardWillChange(_ note: Notification) {
        guard let info = note.userInfo,
              let value = info[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue else { return }
        let frame = view.convert(value.cgRectValue, from: nil)
        let overlap = max(0, view.bounds.maxY - frame.minY)
        let duration = (info[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
        applyBarPosition(overlap: overlap, duration: duration)
    }

    @objc private func keyboardWillHide(_ note: Notification) {
        let duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
        applyBarPosition(overlap: 0, duration: duration)
    }

    private func applyBarPosition(overlap: CGFloat, duration: Double) {
        let pad: CGFloat = overlap > 0 ? 10 : (view.safeAreaInsets.bottom + 12)
        barBottom.constant = -(overlap + pad)
        UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseOut]) {
            self.view.layoutIfNeeded()
        }
    }

    // MARK: - 和电视同步

    private func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.55, repeats: true) { [weak self] _ in
            self?.poll()
        }
    }

    private func poll() {
        guard let url = URL(string: activeBase + "api/ime") else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 4
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { [weak self] data, _, error in
            guard let self = self else { return }
            DispatchQueue.main.async {
                guard error == nil, let data = data,
                      let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let shown = obj["shown"] as? Bool else {
                    // 轮询失败：电视服务可能挂了。连续 8 次（约 5 秒）失败就把
                    // 灵动岛撤下；恢复后（页面还活着）再挂回去。
                    self.pollFailStreak += 1
                    if self.pollFailStreak == 8, #available(iOS 16.2, *) {
                        ActivityManager.shared.end()
                    }
                    return
                }
                if self.pollFailStreak >= 8 && self.pageAlive,
                   #available(iOS 16.2, *) {
                    ActivityManager.shared.start()      // 服务回来了 → 重新挂上
                }
                self.pollFailStreak = 0
                // 顺带跟踪电视音量：网页滑条或别的入口改了音量，这里 0.55s 内就跟上
                if let vol = obj["vol"] as? Int { self.tvVol = vol }
                if shown {
                    self.offStreak = 0
                    self.showBar()
                } else {
                    self.offStreak += 1
                    // 连续两次读不到焦点才收，挡住输入法切换时的瞬时抖动
                    if self.offStreak >= 2 { self.hideBar() }
                }
            }
        }.resume()
    }

    private func post(text: String, enter: Bool) {
        guard let url = URL(string: activeBase + "api/text") else { return }
        let payload: [String: Any] = ["text": text, "enter": enter, "replace": true]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        req.timeoutInterval = 5
        URLSession.shared.dataTask(with: req).resume()
    }

    @objc private func textChanged() {
        debounce?.invalidate()
        debounce = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            let v = self.field.text ?? ""
            if let last = self.lastSent, last == v { return }
            self.lastSent = v
            self.post(text: v, enter: false)   // 整段覆盖：电视上退格也跟着删
        }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        debounce?.invalidate()
        let v = textField.text ?? ""
        post(text: v, enter: true)
        textField.text = ""
        lastSent = ""
        return false
    }

    // MARK: - 服务器地址

    @objc private func handleLongPress(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began else { return }
        editServer()
    }

    @objc private func editServer() {
        let alert = UIAlertController(title: "服务器地址",
                                      message: "填电脑上遥控服务地址，例如 192.168.3.14:8899",
                                      preferredStyle: .alert)
        alert.addTextField { tf in
            tf.text = UserDefaults.standard.string(forKey: Self.serverKey) ?? Self.defaultServer
            tf.keyboardType = .URL
            tf.autocapitalizationType = .none
            tf.autocorrectionType = .no
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "保存", style: .default) { _ in
            let v = alert.textFields?.first?.text ?? ""
            UserDefaults.standard.set(v, forKey: Self.serverKey)
            self.failIdx = 0                     // 从新主地址开始轮
            self.load()
            self.startPolling()
        })
        present(alert, animated: true)
    }
}

// MARK: - WKScriptMessageHandler

extension RemoteViewController: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        if message.name == "motion" {
            airMouse.handle(message.body)
            return
        }
        guard message.name == "haptic" else { return }
        fireHaptic((message.body as? String) ?? "light")
    }
}

// MARK: - WKNavigationDelegate

extension RemoteViewController: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        errorBox.isHidden = true
        prepareHaptics()
        // 这一跳真的打开了 → 记进历史最前，下次启动优先试它（校园网挡 mDNS 时 IP 直连就靠这个）
        rememberGood(activeBase)
        // 遥控会话就绪 → 灵动岛挂上「运行中」（回主屏幕/锁屏一直显示）
        pageAlive = true
        pollFailStreak = 0
        if #available(iOS 16.2, *) { ActivityManager.shared.start() }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        rotateCandidate()
        pageAlive = false
        if #available(iOS 16.2, *) { ActivityManager.shared.end() }
        showError("连不上 \(activeBase)\n正在轮换历史地址，每 4 秒换一个试，电脑那边弄好后不用动手机。\n候选：\(candidates.joined(separator: "  "))")
        scheduleRetry()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        rotateCandidate()
        pageAlive = false
        if #available(iOS 16.2, *) { ActivityManager.shared.end() }
        showError("页面加载失败：\(error.localizedDescription)\n正在轮换历史地址，每 4 秒换一个试。")
        scheduleRetry()
    }

    /// 当前候选失败 → 下次换下一个试
    private func rotateCandidate() {
        let n = candidates.count
        failIdx = n > 0 ? (failIdx + 1) % n : 0
    }

    /// 换网络后 mDNS 要 15 秒内重新广播，服务也要起来 —— 失败别只挂一个死提示
    private func scheduleRetry() {
        retryTimer?.invalidate()
        retryTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: false) { [weak self] _ in
            guard let self = self, self.view.window != nil else { return }   // 页面已关就别再轮
            self.load()
        }
    }

    private func showError(_ text: String) {
        errorLabel.text = text
        errorBox.isHidden = false
        view.bringSubviewToFront(errorBox)
    }
}

// MARK: - 手势并存

extension RemoteViewController: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }
}
