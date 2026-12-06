import Foundation
import CoreMotion

/// 空中鼠标（手机姿态 → 光标位移）
///
/// 为什么必须放在原生：WKWebView 里 `DeviceOrientationEvent` 派不派发，取决于系统
/// 版本和权限策略，不能依赖。原生用 CMMotionManager 拿 60Hz 姿态，自己算位移、
/// 自己 POST 给服务端；网页只负责开关和参数（灵敏度 / 电视还是电脑）。
///
/// 算法：从姿态旋转矩阵取出「手机指向」，相邻两帧的水平转角与俯仰角之差 × 灵敏度
/// = 像素位移。用转角的差而不是陀螺仪角速度，方向不用管手机怎么拿都能算。
///
/// 方向（实测校准，别照公式推）：
///   · 左右两支的 yaw 完全一致，整体取反；
///   · 上下两支的 vz 符号天生相反：平放时手往下压，手机顶部翘起来（pitch 变大），
///     指向反而朝上；立着拿时指向就是手的方向。所以平放取反、立着不动。
///
/// 电视模式也是真光标（挪进 MuMu 客户区，MuMu 自己画一个小圆点），所以两种模式
/// 同一套增益、同一套方向修正；点按/双击由网页端发。
final class AirMouse {

    private let manager = CMMotionManager()
    private let queue = OperationQueue()
    private let lock = NSLock()

    private var running = false
    private var target = "tv"
    private var sens: Double = 1.0
    private var base = ""

    private var lastYaw: Double?
    private var lastPitch: Double?
    private var accX: Double = 0
    private var accY: Double = 0
    private var lastFlush = Date()

    /// 每弧度多少像素。电视和电脑都是真光标，同一套增益，不用再分模式。
    private let gain = 2400.0

    func setServerBase(_ s: String) {
        base = s.hasSuffix("/") ? s : s + "/"
    }

    func handle(_ body: Any) {
        guard let d = body as? [String: Any], let cmd = d["cmd"] as? String else { return }
        switch cmd {
        case "start":
            if let t = d["target"] as? String { target = t }
            if let n = d["sens"] as? NSNumber { sens = max(0.2, min(3.2, n.doubleValue)) }
            start()
        case "stop":
            stop()
        case "opt":
            if let t = d["target"] as? String { target = t }
            if let n = d["sens"] as? NSNumber { sens = max(0.2, min(3.2, n.doubleValue)) }
        case "calib":
            lock.lock(); lastYaw = nil; lastPitch = nil; lock.unlock()
        default:
            break
        }
    }

    // MARK: - 启停

    private func start() {
        guard manager.isDeviceMotionAvailable, !running else { return }
        running = true
        lock.lock()
        lastYaw = nil; lastPitch = nil
        accX = 0; accY = 0; lastFlush = Date()
        lock.unlock()

        queue.qualityOfService = .userInteractive
        manager.deviceMotionUpdateInterval = 1.0 / 60.0
        manager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: queue) { [weak self] motion, _ in
            guard let self = self, let m = motion else { return }
            self.step(m)
        }
    }

    private func stop() {
        guard running else { return }
        running = false
        manager.stopDeviceMotionUpdates()
        flush()                       // 收尾：剩下的零头也要落到光标上
    }

    // MARK: - 核心

    private func step(_ m: CMDeviceMotion) {
        guard running else { return }
        let r = m.attitude.rotationMatrix
        // 立着拿（|pitch| > 45°）→ 指向 = 手机背面（-Z，矩阵第三列取反）
        // 平着拿 → 指向 = 手机顶部（+Y，矩阵第二列）
        let upright = abs(m.attitude.pitch) > 0.7853981634
        var vx = upright ? -Double(r.m13) : Double(r.m12)
        var vy = upright ? -Double(r.m23) : Double(r.m22)
        var vz = upright ? -Double(r.m33) : Double(r.m32)
        let len = (vx * vx + vy * vy + vz * vz).squareRoot()
        guard len > 0.0001 else { return }
        vx /= len; vy /= len; vz /= len

        let yaw = atan2(vx, vy)
        let pitch = asin(max(-1, min(1, vz)))

        lock.lock()
        guard let ly = lastYaw, let lp = lastPitch else {
            lastYaw = yaw; lastPitch = pitch
            lock.unlock()
            return
        }
        var dYaw = yaw - ly
        if dYaw > .pi { dYaw -= 2 * .pi } else if dYaw < -.pi { dYaw += 2 * .pi }
        let dPitch = pitch - lp
        lastYaw = yaw; lastPitch = pitch

        // 指天 / 指地：水平角没有意义，丢掉这一帧
        if (vx * vx + vy * vy).squareRoot() < 0.17 { lock.unlock(); return }
        // 单帧超过 20°：传感器毛刺或参考系切换，认了但不移动
        if abs(dYaw) > 0.35 || abs(dPitch) > 0.35 { lock.unlock(); return }
        let dz = 0.0008                       // 手抖死区
        let mYaw = abs(dYaw) < dz ? 0.0 : dYaw
        let mPitch = abs(dPitch) < dz ? 0.0 : dPitch
        if mYaw == 0 && mPitch == 0 { lock.unlock(); return }

        accX -= mYaw * gain * sens            // 左右整体取反
        accY += (upright ? -1.0 : 1.0) * mPitch * gain * sens   // 上下：平放取反

        var sx = 0, sy = 0
        if Date().timeIntervalSince(lastFlush) >= 0.04 {   // 25Hz 一包，够顺
            sx = Int(accX.rounded()); sy = Int(accY.rounded())
            accX -= Double(sx); accY -= Double(sy)
            lastFlush = Date()
        }
        let tgt = target
        lock.unlock()

        if sx != 0 || sy != 0 { post(dx: sx, dy: sy, target: tgt) }
    }

    private func flush() {
        lock.lock()
        let sx = Int(accX.rounded()), sy = Int(accY.rounded())
        accX -= Double(sx); accY -= Double(sy)
        let tgt = target
        lock.unlock()
        if sx != 0 || sy != 0 { post(dx: sx, dy: sy, target: tgt) }
    }

    private func post(dx: Int, dy: Int, target: String) {
        guard let url = URL(string: base + "api/mouse") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 4
        let payload: [String: Any] = ["act": "move", "dx": dx, "dy": dy, "target": target]
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        URLSession.shared.dataTask(with: req) { _, _, _ in }.resume()
    }

    deinit {
        if running {
            manager.stopDeviceMotionUpdates()
        }
    }
}
