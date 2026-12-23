import Foundation
import UIKit
import Capacitor
import ARKit
import SceneKit
import CoreImage
import ImageIO
import ReplayKit
import AudioToolbox
import CoreMotion

/// Capacitor plugin: the live, world-anchored AR putt line.
///
/// The camera + ARKit view sits BEHIND the (transparent) web view, so every button and
/// label is the normal Tap-In web UI, while the putt line is real 3D geometry pinned to
/// the green. Walk around it and it stays put.
///
/// Native does only what the web layer can't:
///  • world tracking (gravity aligned; "east/north" are just the session's fixed X and −Z axes)
///  • small camera frames for the web layer's ball / flag detector
///  • ray-casts from a pixel to the ground (LiDAR depth when available)
///  • a height grid of the turf from the LiDAR mesh
///  • drawing the lines and markers the web layer computes
/// JS name: "ArPutt"  (see src/lib/arPutt.ts)
@objc(ArPuttPlugin)
public class ArPuttPlugin: CAPPlugin, CAPBridgedPlugin, ARSessionDelegate, RPPreviewViewControllerDelegate {
    public let identifier = "ArPuttPlugin"
    public let jsName = "ArPutt"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "isAvailable", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "start", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "stop", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setDetect", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "locate", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "tap", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "project", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "heights", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "depth", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setScene", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "pin", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "anchorAt", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "anchorClear", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "relocalize", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "recStart", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "recStop", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "buzz", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "diagStart", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "diagStop", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "diagStatus", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "diagNote", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "diagList", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "diagAddFile", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "diagExport", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "diagDelete", returnType: CAPPluginReturnPromise),
    ]

    // MARK: a buzz in the hand

    /// A step of a scan is done (or the scan is): felt in the hand, so the screen needn't be read
    /// in the rain. `strong`: the long buzz (the scan is complete); otherwise a short double tap.
    @objc func buzz(_ call: CAPPluginCall) {
        let strong = call.getBool("strong") ?? false
        DispatchQueue.main.async {
            if strong {
                AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
            } else {
                let g = UINotificationFeedbackGenerator()
                g.prepare()
                g.notificationOccurred(.success)
            }
            call.resolve()
        }
    }

    // MARK: record the AR view (the real putt with the line on it)

    /// Starts a screen recording (iOS asks the golfer to allow it the first time).
    @objc func recStart(_ call: CAPPluginCall) {
        let rec = RPScreenRecorder.shared()
        guard rec.isAvailable else { call.reject("Screen recording isn't available right now"); return }
        if rec.isRecording { call.resolve(); return }
        rec.isMicrophoneEnabled = false
        rec.startRecording { err in
            if let e = err { call.reject(e.localizedDescription) } else { call.resolve() }
        }
    }

    /// Stops and hands the clip to the iPhone's share sheet: Save Video, AirDrop, Messages, Files.
    /// (Apple's own preview screen sat up under the status bar here and its X / Save didn't respond.)
    @objc func recStop(_ call: CAPPluginCall) {
        let rec = RPScreenRecorder.shared()
        guard rec.isRecording else { call.resolve(["shown": false]); return }
        if #available(iOS 14.0, *) {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("Tap-In putt \(Int(Date().timeIntervalSince1970)).mp4")
            try? FileManager.default.removeItem(at: url)
            rec.stopRecording(withOutput: url) { err in
                DispatchQueue.main.async {
                    if let e = err { call.reject(e.localizedDescription); return }
                    guard let vc = self.bridge?.viewController else { call.reject("Couldn't show the recording"); return }
                    let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
                    if let pop = share.popoverPresentationController {
                        pop.sourceView = vc.view
                        pop.sourceRect = CGRect(x: vc.view.bounds.midX, y: vc.view.bounds.maxY - 120, width: 1, height: 1)
                    }
                    vc.present(share, animated: true)
                    call.resolve(["shown": true])
                }
            }
            return
        }
        rec.stopRecording { preview, err in
            DispatchQueue.main.async {
                guard let p = preview else { call.reject(err?.localizedDescription ?? "Nothing was recorded"); return }
                p.previewControllerDelegate = self
                self.bridge?.viewController?.present(p, animated: true)
                call.resolve(["shown": true])
            }
        }
    }

    public func previewControllerDidFinish(_ previewController: RPPreviewViewController) {
        previewController.dismiss(animated: true)
    }

    private var sceneView: ARSCNView?
    private let root = SCNNode()
    private var cams: [(id: Int, cam: ARCamera)] = []
    private var frameId = 0
    private var detectOn = true
    /// fast = small frames ~15 per second, for following a rolling ball or the putter head
    private var fastFrames = false
    private var encoding = false
    private var lastFrameT: TimeInterval = 0
    private var lastStatusT: TimeInterval = 0
    private var hasLidar = false
    private let ci = CIContext()
    private var savedBackground: UIColor?

    // Pinning the scene to the real ground. ARKit corrects its own drift by nudging anchors, not
    // the raw world axes. One anchor is dropped at the first ball; everything the web layer sees
    // (ball, cup, heights, camera) is given in that anchor's frame as it was when dropped, and the
    // drawing follows the anchor, so the line, ball and cup stay on the same blades of grass.
    private var pinAnchor: ARAnchor?
    private var pin0 = matrix_identity_float4x4
    /// where the pinned spot was in ARKit's world when it was pinned, and how far ARKit has moved it since
    private var pinWorld0 = SIMD3<Float>(0, 0, 0)
    private var pinDrift: Float = 0
    /// the tip ARKit has given the pinned anchor (a slope, east and north), and whether it is kept out of the scene (`pin`'s `level`; on unless told otherwise)
    private var pinTip = SIMD2<Float>(0, 0)
    private var keepLevel = true
    /// scene frame → current world, and back
    private var delta = matrix_identity_float4x4
    private var deltaInv = matrix_identity_float4x4
    // The whole-green scan's anchors (0.14.5): one on the cup, one on the ball at START. Nothing is
    // pinned to them (the scene stays as it is: that is `pin`, Live AR's); each status says where
    // ARKit has them now, in the scene, and in which of the phone's maps (`mapEpoch`) each was set
    // down. ARKit moves anchors when it corrects its map; the web layer moves the scan with them
    // (src/ar/lock.ts), and goes by them only while they're in the present map. (JS: anchorAt, anchorClear.)
    private var locks: [String: (anchor: ARAnchor, epoch: Int)] = [:]

    // Has the phone's map of the world restarted? Counted up when the session is interrupted (the
    // app left the screen, a call), when it fails, and when the camera's position jumps further in
    // one frame than a phone can move. The web layer throws away what it measured before (see
    // src/ar/track.ts): ground from two maps laid over each other gave 10–17 cm cliffs on a green.
    private var mapEpoch = 0
    private var everNormal = false
    // Carrying the scene through a restart. When ARKit's tracking starts over, its map begins again
    // at wherever the camera is, turned however it's facing. But the camera itself has hardly moved
    // between the last picture before and the first picture after (a sixtieth of a second): its
    // place in the scene just before IS its place in the scene just after. That ties the new map
    // to the scene, so what was measured and drawn carries on. (What's lost is only how far the
    // phone moved while it had no tracking.)
    private var lastCamScene: simd_float4x4?
    private var lastWasInit = true
    private var lastFrameTime: TimeInterval = 0
    private var carried = 0
    // Restarts that could NOT be carried: the app left the screen (a call, another app), the
    // session failed, or pictures stopped coming for more than a second. The phone may have been
    // walked anywhere meanwhile, so "the camera is where it was" isn't true and nothing ties the
    // new map to the scene. The web layer starts over when this goes up (`lost` in the status).
    private var lostCount = 0
    private var noCarry = false
    // The camera was interrupted (the app left the screen: another app, a call; on the first real
    // phone also every screenshot and the share sheet). ARKit starts its map over when it comes
    // back. If that's within a few seconds the phone can't have gone far (on a tripod it hasn't
    // moved at all), so the scene is carried across as for any restart. Until 0.13.7 every
    // interruption counted as lost: eight times in one 17-minute session, each one throwing away
    // the scan round the cup, the ball and the cup. Longer than that, it's lost as before.
    private var interrupted = false
    // (the last picture before the interruption, and when: what comes after is measured against it)
    private var interruptCam: simd_float4x4?
    private var interruptTime: TimeInterval = 0
    private static let carryGap: TimeInterval = 1.0
    private static let carryGapInterrupted: TimeInterval = 6.0
    // Finding its place again (0.14.5; the whole-green scan only, which turns it on: `relocalize`).
    // After an interruption ARKit can look for the map it had instead of starting a new one, but
    // only if it's asked to (sessionShouldAttemptRelocalization; until 0.14.5 it never was, so
    // every screenshot started a new map and the scene was carried across on a guess). When it
    // finds it, everything is exactly where it was: nothing is carried or guessed, `mapEpoch`
    // doesn't change, and the scan's anchors hold. While it looks, where it says the camera is
    // means nothing, so there is no jump check. Not found in `relocGiveUp` seconds: its map starts
    // over and that counts as lost (the scan then asks for the cup and the ball again). Off for
    // everything else: Live AR and the scan round the cup go on exactly as before.
    private var relocalizeOn = false
    private var relocSince: TimeInterval = 0
    private var relocalized = 0
    private static let relocGiveUp: TimeInterval = 8.0
    // Sudden steps of the phone's own position (the drift project, phase B; StepWatch.swift). The
    // phone's map drifts as it is walked, and when the phone notices it takes the drift back all at
    // once, between camera frames, with tracking "normal" throughout: 8 to 22 cm on Ryan's carpet.
    // Every camera frame goes through the watch while tracking is normal and the map is the same
    // map; each step found is counted, told in the status (the last few, in the scene) and written
    // into the recording. Nothing else here acts on one: what a step means for a scan is the web
    // layer's business.
    private var stepper = StepWatch()
    private var stepEpoch = 0
    private var stepCount = 0
    private var stepList: [[String: Any]] = []

    // MARK: the raw LiDAR recording (0.14.7; DiagRecorder.swift writes it, src/ar/rawRec.ts reads it)

    // Off unless the web layer turns it on (the Accuracy lab's switch, for a whole-green scan or a
    // Scan verification). While on: every depth picture the scan asks for (`depth`) is kept as the
    // sensor gave it, with its confidence map, the camera's pose and lens numbers; the phone's pose
    // at every camera frame; the motion sensors; and notes of what the app did. Nothing about how a
    // picture is read or a scan is made changes: the recorder only copies what's already there.
    // The files are in the app's Documents ("Tap-In recordings/<name>/"), so they also show in the
    // Files app (On My iPhone › Tap-In), and are left out of the phone's backups.
    private var diag: DiagRecorder?
    private let diagMotion = CMMotionManager()
    private let diagMotionQ = OperationQueue()
    /// why the last recording stopped ("" while one is on, or if it was stopped by the app)
    private var diagWhy = ""
    private var diagFreeT: TimeInterval = 0
    /// recording stops by itself when the phone has less room than this left, bytes
    private static let diagMinFree: Int64 = 500_000_000
    // (the drift project, phase B) Also kept while recording: a camera picture every `diagCamEvery`
    // seconds (0: none), `diagCamW` pixels wide; the scan's anchors whenever ARKit moves one; the
    // phone's smoothed depth beside the raw, one picture in five, when the session has it on.
    private var diagCamEvery: TimeInterval = 1.0
    private var diagCamW = 960
    private var diagCamT: TimeInterval = 0
    private var diagCamBusy = false
    private var diagAnchorT: TimeInterval = 0
    private var diagAnchorLast: [String: (Double, Double, Double)] = [:]
    private var diagDepthN = 0

    private static func diagRoot() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Tap-In recordings", isDirectory: true)
    }

    /// room left on the phone, bytes (−1: couldn't be told)
    private static func diagFree() -> Int64 {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        if let v = try? docs.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]), let n = v.volumeAvailableCapacityForImportantUsage { return n }
        return -1
    }

    /// A recording's name is a folder and part of its files' names: letters, digits, - and _ only.
    private static func diagId(_ s: String) -> String {
        var out = ""
        for ch in s.unicodeScalars where out.count < 60 {
            if CharacterSet.alphanumerics.contains(ch) || ch == "-" || ch == "_" { out.unicodeScalars.append(ch) }
        }
        return out.isEmpty ? "recording" : out
    }

    /// A file's name inside a recording's folder: the same, with dots (never first, never two together).
    private static func diagFile(_ s: String) -> String {
        var out = ""
        var lastDot = true
        for ch in s.unicodeScalars where out.count < 80 {
            if ch == "." {
                if !lastDot { out.unicodeScalars.append(ch) }
                lastDot = true
            } else if CharacterSet.alphanumerics.contains(ch) || ch == "-" || ch == "_" {
                out.unicodeScalars.append(ch)
                lastDot = false
            }
        }
        return out.isEmpty ? "file.txt" : out
    }

    private static func diagCols(_ m: simd_float4x4) -> [Float] {
        let c = m.columns
        return [c.0.x, c.0.y, c.0.z, c.0.w, c.1.x, c.1.y, c.1.z, c.1.w, c.2.x, c.2.y, c.2.z, c.2.w, c.3.x, c.3.y, c.3.z, c.3.w]
    }

    /// tracking (0 none, 1 limited, 2 normal) and, when limited, why (1 starting, 2 finding its place, 3 moving too fast, 4 too little to see, 5 other)
    private static func diagTracking(_ s: ARCamera.TrackingState) -> (UInt8, UInt8) {
        switch s {
        case .normal: return (2, 0)
        case .notAvailable: return (0, 0)
        case .limited(let why):
            switch why {
            case .initializing: return (1, 1)
            case .relocalizing: return (1, 2)
            case .excessiveMotion: return (1, 3)
            case .insufficientFeatures: return (1, 4)
            @unknown default: return (1, 5)
            }
        }
    }

    /// Something the phone itself did or saw (a sudden step, the scene carried, its place lost or
    /// found, an anchor moved), into the recording. `t`: the camera's clock.
    private func diagEvent(_ k: String, t: TimeInterval, _ data: [String: Any] = [:]) {
        guard let r = diag else { return }
        var o = data
        o["k"] = k
        o["by"] = "phone"
        // (a number that isn't one would stop the JSON being made at all: then nothing is written)
        guard JSONSerialization.isValidJSONObject(o), let d = try? JSONSerialization.data(withJSONObject: o), let js = String(data: d, encoding: .utf8) else { return }
        r.note(t: t, json: js)
    }

    /// The scan's anchors, where ARKit has them now (in the scene), and the map each was set down in.
    private func lockList(_ frame: ARFrame) -> [[String: Any]] {
        if locks.isEmpty { return [] }
        var now: [UUID: simd_float4x4] = [:]
        for a in frame.anchors where !(a is ARMeshAnchor) { now[a.identifier] = a.transform }
        var out: [[String: Any]] = []
        for (lockId, l) in locks {
            let tr = now[l.anchor.identifier] ?? l.anchor.transform
            let p = simd_mul(deltaInv, tr.columns.3)
            out.append(["id": lockId, "e": Double(p.x), "n": Double(-p.z), "u": Double(p.y), "epoch": l.epoch])
        }
        return out
    }

    /// The scan's anchors into the recording: each when it is new and whenever ARKit has moved it
    /// by 2 mm, looked at once a second. (Whether ARKit moves them at all when it corrects its map
    /// is one of the things the recording is for.)
    private func diagAnchors(_ frame: ARFrame) {
        let t = frame.timestamp
        guard diag != nil, !locks.isEmpty, t - diagAnchorT >= 1.0 else { return }
        diagAnchorT = t
        var rows: [[Any]] = []
        for l in lockList(frame) {
            guard let id = l["id"] as? String, let e = l["e"] as? Double, let n = l["n"] as? Double, let u = l["u"] as? Double, let ep = l["epoch"] as? Int else { continue }
            if let was = diagAnchorLast[id] {
                let dx = was.0 - e
                let dy = was.1 - n
                let dz = was.2 - u
                if (dx * dx + dy * dy + dz * dz).squareRoot() < 0.002 { continue }
            }
            diagAnchorLast[id] = (e, n, u)
            rows.append([id, (e * 10000).rounded() / 10000, (n * 10000).rounded() / 10000, (u * 10000).rounded() / 10000, ep])
        }
        if !rows.isEmpty { diagEvent("anchors", t: t, ["a": rows, "epoch": mapEpoch]) }
    }

    /// The camera's picture into the recording, every `diagCamEvery` seconds: as the sensor has it
    /// (not turned upright), made smaller, with the lens numbers for its own size and the camera's pose.
    private func diagCam(_ r: DiagRecorder, frame: ARFrame) {
        let t = frame.timestamp
        guard diagCamEvery > 0, !diagCamBusy, t - diagCamT >= diagCamEvery else { return }
        let img = CIImage(cvPixelBuffer: frame.capturedImage)
        let res = frame.camera.imageResolution
        guard img.extent.width > 1, res.width > 0, res.height > 0 else { return }
        diagCamT = t
        let scale = min(1.0, CGFloat(diagCamW) / img.extent.width)
        let small = img.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let w = Int(small.extent.width.rounded())
        let h = Int(small.extent.height.rounded())
        let K = frame.camera.intrinsics
        let sx = Float(w) / Float(res.width)
        let sy = Float(h) / Float(res.height)
        let k: [Float] = [K[0][0] * sx, K[1][1] * sy, K[2][0] * sx, K[2][1] * sy]
        let cam = Self.diagCols(frame.camera.transform)
        let scene = Self.diagCols(simd_mul(deltaInv, frame.camera.transform))
        let ctx = ci
        diagCamBusy = true
        DispatchQueue.global(qos: .utility).async {
            let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
            let data = ctx.jpegRepresentation(of: small, colorSpace: CGColorSpaceCreateDeviceRGB(), options: [quality: 0.55])
            if let d = data { r.picture(t: t, w: w, h: h, k: k, cam: cam, scene: scene, jpeg: d) }
            DispatchQueue.main.async { self.diagCamBusy = false }
        }
    }

    /// A sudden step the watch has found: counted, kept for the status (in the scene: east, north,
    /// up) and written into the recording.
    private func stepFound(_ sp: StepWatch.Step) {
        stepCount += 1
        let v = simd_mul(deltaInv, SIMD4<Float>(sp.dx, sp.dy, sp.dz, 0))
        let one: [String: Any] = [
            "i": stepCount, "t0": sp.t0, "t": sp.t,
            "e": Double(v.x), "n": Double(-v.z), "u": Double(v.y), "m": Double(sp.m),
            "yawDeg": Double(sp.yaw) * 180 / Double.pi, "frames": sp.frames, "long": sp.long, "epoch": mapEpoch,
        ]
        stepList.append(one)
        if stepList.count > 12 { stepList.removeFirst() }
        diagEvent("step", t: sp.t, one)
    }

    /// Stops the recording, if one is on. Returns what was kept.
    @discardableResult
    private func diagEnd(why: String) -> [String: Any]? {
        guard let r = diag else { return nil }
        diagMotion.stopDeviceMotionUpdates()
        diag = nil
        diagWhy = why
        return r.stop()
    }

    @objc func diagStart(_ call: CAPPluginCall) {
        let id = Self.diagId(call.getString("id") ?? "")
        let note = call.getString("note") ?? ""
        let app = call.getString("app") ?? ""
        // (a camera picture every so many seconds, 0 for none; and how wide, in pixels)
        let camEvery = max(0.0, min(60.0, call.getDouble("cam") ?? 1.0))
        let camW = max(320, min(1920, call.getInt("camW") ?? 960))
        DispatchQueue.main.async {
            self.diagEnd(why: "")
            let free = Self.diagFree()
            if free >= 0 && free < 2 * Self.diagMinFree {
                call.reject("Not enough room on the phone to record (\(free / 1_000_000) MB free)")
                return
            }
            var root = Self.diagRoot()
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            var rv = URLResourceValues()
            rv.isExcludedFromBackup = true
            try? root.setResourceValues(rv)
            var sys = utsname()
            uname(&sys)
            let model = Mirror(reflecting: sys.machine).children.reduce("") { acc, el -> String in
                guard let v = el.value as? Int8, v != 0 else { return acc }
                return acc + String(UnicodeScalar(UInt8(v)))
            }
            let head: [String: Any] = [
                "v": 2, "id": id, "t0": ProcessInfo.processInfo.systemUptime, "wall": Date().timeIntervalSince1970,
                "depthUnitM": DiagRecorder.depthUnit, "device": model, "os": UIDevice.current.systemVersion, "app": app, "note": note,
                "camEvery": camEvery, "camW": camW,
            ]
            guard let r = DiagRecorder(dir: root.appendingPathComponent(id, isDirectory: true), id: id, head: head) else {
                call.reject("Couldn't start the recording")
                return
            }
            self.diag = r
            self.diagWhy = ""
            self.diagFreeT = 0
            self.diagCamEvery = camEvery
            self.diagCamW = camW
            self.diagCamT = 0
            self.diagCamBusy = false
            self.diagAnchorT = 0
            self.diagAnchorLast = [:]
            self.diagDepthN = 0
            // the motion sensors, 100 times a second (the same clock as the camera's frames)
            if self.diagMotion.isDeviceMotionAvailable {
                self.diagMotion.deviceMotionUpdateInterval = 1.0 / 100.0
                self.diagMotion.startDeviceMotionUpdates(to: self.diagMotionQ) { m, _ in
                    guard let m = m else { return }
                    let a = m.attitude.quaternion
                    let w = m.rotationRate
                    let g = m.gravity
                    let u = m.userAcceleration
                    r.motion(t: m.timestamp, v: [
                        Float(a.x), Float(a.y), Float(a.z), Float(a.w),
                        Float(w.x), Float(w.y), Float(w.z),
                        Float(g.x), Float(g.y), Float(g.z),
                        Float(u.x), Float(u.y), Float(u.z),
                    ])
                }
            }
            call.resolve(["on": true, "id": id, "freeBytes": Double(free)])
        }
    }

    @objc func diagStop(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            var s: [String: Any] = self.diagEnd(why: "") ?? [:]
            s["on"] = false
            s["freeBytes"] = Double(Self.diagFree())
            call.resolve(s)
        }
    }

    @objc func diagStatus(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            var s: [String: Any] = self.diag?.stats ?? [:]
            s["on"] = self.diag != nil
            s["why"] = self.diagWhy
            s["freeBytes"] = Double(Self.diagFree())
            call.resolve(s)
        }
    }

    /// Something the app did (a cup marked, a correction, a step begun), as JSON, into the recording.
    @objc func diagNote(_ call: CAPPluginCall) {
        let json = call.getString("json") ?? ""
        DispatchQueue.main.async {
            if let r = self.diag, !json.isEmpty { r.note(t: ProcessInfo.processInfo.systemUptime, json: json) }
            call.resolve()
        }
    }

    /// The recordings on the phone, newest first.
    @objc func diagList(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            let cur = self.diag?.id ?? ""
            DispatchQueue.global(qos: .utility).async {
                let fm = FileManager.default
                var out: [[String: Any]] = []
                let dirs = (try? fm.contentsOfDirectory(at: Self.diagRoot(), includingPropertiesForKeys: [.creationDateKey], options: [.skipsHiddenFiles])) ?? []
                for d in dirs {
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: d.path, isDirectory: &isDir), isDir.boolValue else { continue }
                    let files = (try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])) ?? []
                    var bytes = 0
                    var parts = 0
                    // (0.14.12) each file's name and size, in name order: the lab sends one living-room run's files on their own
                    var names: [String] = []
                    var sizes: [Int] = []
                    for f in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                        let n = (try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                        bytes += n
                        names.append(f.lastPathComponent)
                        sizes.append(n)
                        if f.pathExtension == "tprec" { parts += 1 }
                    }
                    let made = (try? d.resourceValues(forKeys: [.creationDateKey]))?.creationDate?.timeIntervalSince1970 ?? 0
                    out.append(["id": d.lastPathComponent, "bytes": bytes, "files": files.count, "parts": parts, "when": made, "on": d.lastPathComponent == cur, "names": names, "sizes": sizes])
                }
                out.sort { (($0["when"] as? Double) ?? 0) > (($1["when"] as? Double) ?? 0) }
                call.resolve(["list": out, "freeBytes": Double(Self.diagFree())])
            }
        }
    }

    /// A file from the web layer into a recording's folder (the scan's own record, the report, the map), so one send carries everything.
    @objc func diagAddFile(_ call: CAPPluginCall) {
        let id = Self.diagId(call.getString("id") ?? "")
        let name = Self.diagFile(call.getString("name") ?? "")
        let text = call.getString("text")
        let b64 = call.getString("base64")
        DispatchQueue.global(qos: .utility).async {
            let dir = Self.diagRoot().appendingPathComponent(id, isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var data: Data?
            if let t = text { data = t.data(using: .utf8) } else if let b = b64 { data = Data(base64Encoded: b) }
            guard let d = data else { call.reject("Nothing to write"); return }
            do {
                try d.write(to: dir.appendingPathComponent(name), options: .atomic)
                call.resolve(["bytes": d.count])
            } catch {
                call.reject(error.localizedDescription)
            }
        }
    }

    /// Everything in a recording's folder to the iPhone's share sheet, in one go.
    @objc func diagExport(_ call: CAPPluginCall) {
        let id = Self.diagId(call.getString("id") ?? "")
        // (0.14.10) `ids`: several recordings' folders in one go (the living-room procedure's runs).
        // Each recording's own files carry its name, and the app's files in it carry the run's label.
        let more = (call.getArray("ids") ?? []).compactMap { $0 as? String }.map { Self.diagId($0) }
        let ids: [String] = more.isEmpty ? [id] : more
        // (0.14.12) `pick`: only these files, each as "<folder>/<file>" (one living-room run sent on its own); none: every file in the folders
        var pick = Set<String>()
        for p in (call.getArray("pick") ?? []).compactMap({ $0 as? String }) {
            guard let cut = p.firstIndex(of: "/") else { continue }
            pick.insert(Self.diagId(String(p[..<cut])) + "/" + Self.diagFile(String(p[p.index(after: cut)...])))
        }
        DispatchQueue.main.async {
            // (a recording still being made is closed first: its files are then whole)
            if let cur = self.diag?.id, ids.contains(cur) { self.diagEnd(why: "sent") }
            var files: [URL] = []
            for one in ids {
                let dir = Self.diagRoot().appendingPathComponent(one, isDirectory: true)
                let found = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])) ?? []
                let wanted = pick.isEmpty ? found : found.filter { pick.contains(one + "/" + $0.lastPathComponent) }
                files.append(contentsOf: wanted.sorted { $0.lastPathComponent < $1.lastPathComponent })
            }
            guard !files.isEmpty, let vc = self.bridge?.viewController else { call.reject("Nothing recorded to send"); return }
            var bytes = 0
            for f in files { bytes += (try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0 }
            let share = UIActivityViewController(activityItems: files, applicationActivities: nil)
            if let pop = share.popoverPresentationController {
                pop.sourceView = vc.view
                pop.sourceRect = CGRect(x: vc.view.bounds.midX, y: vc.view.bounds.maxY - 120, width: 1, height: 1)
            }
            vc.present(share, animated: true)
            call.resolve(["shown": true, "files": files.count, "bytes": bytes])
        }
    }

    /// Delete one recording (`id`), or all of them.
    @objc func diagDelete(_ call: CAPPluginCall) {
        let id = call.getString("id").map { Self.diagId($0) }
        DispatchQueue.main.async {
            if id == nil || self.diag?.id == id { self.diagEnd(why: "deleted") }
            if let i = id {
                try? FileManager.default.removeItem(at: Self.diagRoot().appendingPathComponent(i, isDirectory: true))
            } else {
                try? FileManager.default.removeItem(at: Self.diagRoot())
            }
            call.resolve(["freeBytes": Double(Self.diagFree())])
        }
    }

    /// The depth picture the scan is about to use, kept as the sensor gave it.
    /// `smooth`: this is the phone's smoothed depth of the same frame, kept beside the raw one.
    private func diagDepth(_ r: DiagRecorder, frame: ARFrame, depthMap: CVPixelBuffer, conf: CVPixelBuffer?, w: Int, h: Int, k: [Float], toScene: simd_float4x4, smooth: Bool = false) {
        var d = [Float](repeating: 0, count: w * h)
        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        if let base = CVPixelBufferGetBaseAddress(depthMap) {
            let rowBytes = CVPixelBufferGetBytesPerRow(depthMap)
            for y in 0..<h {
                let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: Float32.self)
                for x in 0..<w { d[y * w + x] = row[x] }
            }
        }
        CVPixelBufferUnlockBaseAddress(depthMap, .readOnly)
        var c: [UInt8]? = nil
        if let cm = conf, CVPixelBufferGetWidth(cm) == w, CVPixelBufferGetHeight(cm) == h {
            CVPixelBufferLockBaseAddress(cm, .readOnly)
            if let base = CVPixelBufferGetBaseAddress(cm) {
                let rowBytes = CVPixelBufferGetBytesPerRow(cm)
                var a = [UInt8](repeating: 0, count: w * h)
                for y in 0..<h {
                    let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt8.self)
                    for x in 0..<w { a[y * w + x] = row[x] }
                }
                c = a
            }
            CVPixelBufferUnlockBaseAddress(cm, .readOnly)
        }
        let (trk, why) = Self.diagTracking(frame.camera.trackingState)
        let K = frame.camera.intrinsics
        let res = frame.camera.imageResolution
        let light = Float(frame.lightEstimate?.ambientIntensity ?? -1)
        let feat = Int32(frame.rawFeaturePoints?.points.count ?? -1)
        r.depth(DiagRecorder.Depth(
            t: frame.timestamp, w: w, h: h, tracking: trk, reason: why,
            mapping: UInt8(clamping: frame.worldMappingStatus.rawValue), epoch: Int32(mapEpoch),
            k: k, img: [Float(res.width), Float(res.height)], kFull: [K[0][0], K[1][1], K[2][0], K[2][1]],
            cam: Self.diagCols(frame.camera.transform), scene: Self.diagCols(toScene),
            light: light, feat: feat, depth: d, conf: c), smooth: smooth)
        if smooth { return }
        // room left on the phone, looked at every few seconds: recording stops before the phone is full
        if frame.timestamp - diagFreeT > 5 {
            diagFreeT = frame.timestamp
            let free = Self.diagFree()
            if free >= 0 && free < Self.diagMinFree { diagEnd(why: "full") }
        }
    }

    // MARK: lifecycle

    @objc func isAvailable(_ call: CAPPluginCall) {
        let ok = ARWorldTrackingConfiguration.isSupported
        let lidar = ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
        call.resolve([
            "available": ok,
            "lidar": lidar,
            "reason": ok ? "" : "This device doesn't support AR.",
        ])
    }

    @objc func start(_ call: CAPPluginCall) {
        // (asked for only when the raw recording is on: the phone's smoothed depth as well as the raw, to set the two against each other)
        let smoothed = call.getBool("smoothed") ?? false
        DispatchQueue.main.async {
            guard ARWorldTrackingConfiguration.isSupported else { call.reject("AR isn't supported on this device"); return }
            self.teardown()
            guard let web = self.bridge?.webView, let host = web.superview else { call.reject("Couldn't open the camera view"); return }

            let v = ARSCNView(frame: host.bounds)
            v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            v.automaticallyUpdatesLighting = false
            v.scene = SCNScene()
            v.scene.rootNode.addChildNode(self.root)
            v.session.delegate = self
            host.insertSubview(v, belowSubview: web)

            self.savedBackground = web.backgroundColor
            web.isOpaque = false
            web.backgroundColor = .clear
            web.scrollView.backgroundColor = .clear
            web.scrollView.isOpaque = false

            let cfg = ARWorldTrackingConfiguration()
            // Gravity only. With compass alignment ARKit keeps turning the whole world as the heading
            // estimate settles (worse near a metal tripod), which slid the line, ball and cup sideways.
            cfg.worldAlignment = .gravity
            // No plane detection. With it on, ARKit flattens the LiDAR mesh onto the level planes it
            // finds, and a sloping green comes out as level steps a few centimetres apart (seen in
            // reads sent from the course, Nov 2026: flat patches, 2–9 cm steps between them). The raw
            // mesh keeps the slope. Ray-casts use depth ("estimatedPlane"), which needs no planes.
            let lidar = ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
            if lidar { cfg.sceneReconstruction = .mesh }
            if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) { cfg.frameSemantics.insert(.sceneDepth) }
            if smoothed, ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) { cfg.frameSemantics.insert(.smoothedSceneDepth) }
            v.session.run(cfg, options: [.resetTracking, .removeExistingAnchors])

            self.sceneView = v
            self.hasLidar = lidar
            self.detectOn = true
            self.fastFrames = false
            self.encoding = false
            self.cams = []
            UIApplication.shared.isIdleTimerDisabled = true
            call.resolve(["lidar": lidar])
        }
    }

    @objc func stop(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            self.teardown()
            call.resolve()
        }
    }

    private func teardown() {
        diagEnd(why: "stopped")
        guard let v = sceneView else { return }
        v.session.pause()
        v.session.delegate = nil
        v.removeFromSuperview()
        sceneView = nil
        for n in root.childNodes { n.removeFromParentNode() }
        root.removeFromParentNode()
        root.simdTransform = matrix_identity_float4x4
        pinAnchor = nil
        pin0 = matrix_identity_float4x4
        pinWorld0 = SIMD3<Float>(0, 0, 0)
        pinDrift = 0
        pinTip = SIMD2<Float>(0, 0)
        keepLevel = true
        delta = matrix_identity_float4x4
        deltaInv = matrix_identity_float4x4
        locks = [:]
        mapEpoch = 0
        everNormal = false
        lastCamScene = nil
        lastWasInit = true
        lastFrameTime = 0
        carried = 0
        lostCount = 0
        noCarry = false
        interrupted = false
        interruptCam = nil
        relocalizeOn = false
        relocSince = 0
        relocalized = 0
        interruptTime = 0
        stepper.reset()
        stepEpoch = 0
        stepCount = 0
        stepList = []
        cams = []
        if let web = bridge?.webView {
            web.isOpaque = true
            web.backgroundColor = savedBackground ?? .black
            web.scrollView.backgroundColor = savedBackground ?? .black
        }
        UIApplication.shared.isIdleTimerDisabled = false
    }

    @objc func setDetect(_ call: CAPPluginCall) {
        let on = call.getBool("on") ?? true
        let fast = call.getBool("fast") ?? false
        DispatchQueue.main.async {
            self.fastFrames = fast
            self.detectOn = on
            call.resolve()
        }
    }

    // MARK: per-frame

    public func sessionWasInterrupted(_ session: ARSession) {
        // Whether anything is lost is decided when pictures come again (didUpdate): if ARKit's map
        // started over, by how long they were gone (carried, or lost); if it didn't, nothing is.
        // (The map's count isn't put up here any more: that alone made the app throw everything
        //  away. ARKit starting over shows as its tracking beginning again, which is counted
        //  there, and which the app also sees for itself.)
        if !interrupted {
            interrupted = true
            interruptCam = lastCamScene
            interruptTime = lastFrameTime
        }
        diag?.note(t: ProcessInfo.processInfo.systemUptime, json: "{\"k\":\"interrupted\"}")
    }

    public func sessionInterruptionEnded(_ session: ARSession) {
        diag?.note(t: ProcessInfo.processInfo.systemUptime, json: "{\"k\":\"interruptionEnded\"}")
    }

    public func sessionShouldAttemptRelocalization(_ session: ARSession) -> Bool {
        return relocalizeOn
    }

    public func session(_ session: ARSession, didFailWithError error: Error) {
        diag?.note(t: ProcessInfo.processInfo.systemUptime, json: "{\"k\":\"sessionFailed\"}")
        mapEpoch += 1
        lostCount += 1
        noCarry = true
    }

    public func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let t = frame.timestamp
        // (the recording, when on: the phone's pose at every camera frame)
        if let r = diag {
            let (trk, why) = Self.diagTracking(frame.camera.trackingState)
            r.pose(t: t, cam: Self.diagCols(frame.camera.transform), tracking: trk, reason: why,
                   mapping: UInt8(clamping: frame.worldMappingStatus.rawValue), epoch: Int32(mapEpoch),
                   feat: Int32(frame.rawFeaturePoints?.points.count ?? -1), light: Float(frame.lightEstimate?.ambientIntensity ?? -1))
        }
        var isInit = false
        if case .limited(let why0) = frame.camera.trackingState, case .initializing = why0 { isInit = true }
        // Looking for its old map (see `relocalizeOn`): give up after a while; note when it's found.
        var isReloc = false
        if case .limited(let why1) = frame.camera.trackingState, case .relocalizing = why1 { isReloc = true }
        var justFound = false
        if relocalizeOn {
            if isReloc {
                if relocSince == 0 { relocSince = t }
                if t - relocSince > ArPuttPlugin.relocGiveUp, let v = sceneView, let cfg = v.session.configuration {
                    relocSince = 0
                    lostCount += 1
                    noCarry = true
                    mapEpoch += 1
                    diagEvent("gaveUp", t: t, ["epoch": mapEpoch])
                    DispatchQueue.main.async { v.session.run(cfg, options: [.resetTracking]) }
                }
            } else if relocSince != 0 {
                relocSince = 0
                if case .normal = frame.camera.trackingState {
                    // found: the camera is in the old map again, wherever it was walked meanwhile
                    relocalized += 1
                    justFound = true
                    interrupted = false
                    interruptCam = nil
                    diagEvent("found", t: t, ["epoch": mapEpoch])
                }
            }
        }
        let looking = relocalizeOn && isReloc
        if let a = pinAnchor, let cur = frame.anchors.first(where: { $0.identifier == a.identifier }) {
            let full = simd_mul(cur.transform, simd_inverse(pin0))
            // The scene follows its anchor's place and its turn about the vertical, never its tip: ARKit
            // tips an anchor when it corrects it, its world stays level (see `levelTurn`).
            let d = keepLevel ? ArPuttPlugin.levelTurn(full, holding: pin0.columns.3) : full
            // (how much of the scene's slope that is, rise per metre along its own east and north: told in the status, noted in a recording)
            let up = simd_mul(simd_inverse(full), SIMD4<Float>(0, 1, 0, 0))
            let tip = SIMD2<Float>(-up.x / up.y, up.z / up.y)
            if simd_distance(tip, pinTip) > 0.0005 {
                pinTip = tip
                diagEvent("pinTip", t: t, ["eastPct": Double(tip.x) * 100, "northPct": Double(tip.y) * 100, "kept": !keepLevel])
            }
            delta = d
            deltaInv = simd_inverse(d)
            root.simdTransform = d
            let c = cur.transform.columns.3
            pinDrift = simd_distance(SIMD3<Float>(c.x, c.y, c.z), pinWorld0)
        }
        // Where the camera is in the scene now. It can't jump: more than a phone can move or turn
        // between two pictures means ARKit's map restarted under it (or its tracking has just
        // started over). The scene is carried across: the camera is where it was.
        var camScene = simd_mul(deltaInv, frame.camera.transform)
        // (after an interruption: against the last picture before it, however many have come since)
        let refCam: simd_float4x4? = interrupted ? (interruptCam ?? lastCamScene) : lastCamScene
        let refTime: TimeInterval = interrupted ? interruptTime : lastFrameTime
        if everNormal, !looking, !justFound, let was = refCam {
            let gap = t - refTime
            let dt = Float(max(0.0, min(1.0, gap)))
            let a = was.columns.3
            let b = camScene.columns.3
            let moved = simd_distance(SIMD3<Float>(a.x, a.y, a.z), SIMD3<Float>(b.x, b.y, b.z))
            let f0 = simd_normalize(SIMD3<Float>(-was.columns.2.x, -was.columns.2.y, -was.columns.2.z))
            let f1 = simd_normalize(SIMD3<Float>(-camScene.columns.2.x, -camScene.columns.2.y, -camScene.columns.2.z))
            let turned = acos(max(-1, min(1, simd_dot(f0, f1)))) * 180 / .pi
            // (3 m/s and 400° a second are beyond a hand; the allowance grows if pictures were dropped)
            if moved > 0.3 + 3.0 * dt || turned > 20 + 400 * dt || (isInit && !lastWasInit) {
                if noCarry || gap > (interrupted ? ArPuttPlugin.carryGapInterrupted : ArPuttPlugin.carryGap) {
                    // The map restarted, and pictures had stopped for too long (more than a second
                    // by themselves; more than a few seconds with the camera interrupted): where
                    // the phone went meanwhile isn't known, so "the camera is where it was" isn't
                    // true and nothing is carried.
                    if !noCarry { lostCount += 1 }
                    noCarry = true
                    mapEpoch += 1
                    diagEvent("mapLost", t: t, ["epoch": mapEpoch, "movedM": Double(moved), "turnedDeg": Double(turned), "gapS": gap])
                } else {
                    // Carried by heading and position only. Which way is down comes from the new
                    // map, not the old: both feel gravity directly, and tying them together through
                    // the camera's full attitude (as 0.13.0 did) baked any difference between the
                    // two, and any tipping of the phone between the two pictures, into everything
                    // measured afterwards as a tilt: half a degree is 0.9 % of slope.
                    let full = simd_mul(was, simd_inverse(frame.camera.transform))
                    let yaw = atan2(full.columns.2.x - full.columns.0.z, full.columns.0.x + full.columns.2.z)
                    let cy = cos(yaw)
                    let sy = sin(yaw)
                    var inv = matrix_identity_float4x4
                    inv.columns.0 = SIMD4<Float>(cy, 0, -sy, 0)
                    inv.columns.2 = SIMD4<Float>(sy, 0, cy, 0)
                    let c = frame.camera.transform.columns.3
                    let rc = simd_mul(inv, SIMD4<Float>(c.x, c.y, c.z, 1))
                    inv.columns.3 = SIMD4<Float>(a.x - rc.x, a.y - rc.y, a.z - rc.z, 1)
                    deltaInv = inv
                    delta = simd_inverse(inv)
                    root.simdTransform = delta
                    pinAnchor = nil
                    pinDrift = 0
                    pinTip = SIMD2<Float>(0, 0)
                    carried += 1
                    mapEpoch += 1
                    camScene = simd_mul(deltaInv, frame.camera.transform)
                    diagEvent("carried", t: t, ["epoch": mapEpoch, "movedM": Double(moved), "turnedDeg": Double(turned), "gapS": gap, "yawDeg": Double(yaw) * 180 / Double.pi])
                }
                // (the restart after the interruption has been dealt with, one way or the other)
                interrupted = false
                interruptCam = nil
            }
        }
        // (tracking is running again: from here a restart can be carried once more)
        if case .normal = frame.camera.trackingState {
            noCarry = false
            interrupted = false
            interruptCam = nil
        }
        // (while it looks for its old map, the last picture before stays the one to measure against)
        if !looking {
            lastCamScene = camScene
            lastWasInit = isInit
            lastFrameTime = t
        }
        // Sudden steps of the phone's own position (see `stepper`): looked for while tracking is
        // normal and the map is the same map. A restart of the map is not a step (that is above).
        var trackingNormal = false
        if case .normal = frame.camera.trackingState { trackingNormal = true }
        if trackingNormal && mapEpoch == stepEpoch && !looking && !justFound {
            let c = frame.camera.transform.columns
            if let sp = stepper.update(t: t, x: c.3.x, y: c.3.y, z: c.3.z, r0: (c.0.x, c.1.x, c.2.x), r2: (c.0.z, c.1.z, c.2.z)) { stepFound(sp) }
        } else {
            stepper.reset()
            stepEpoch = mapEpoch
        }
        // (the recording, when on: the scan's anchors when ARKit moves one, and a camera picture now and then)
        if let r = diag {
            diagAnchors(frame)
            diagCam(r, frame: frame)
        }
        if t - lastStatusT > 0.4 {
            lastStatusT = t
            let m = frame.camera.transform
            var state = "normal"
            var reason = ""
            var why = ""
            switch frame.camera.trackingState {
            case .normal:
                state = "normal"
                everNormal = true
            case .notAvailable:
                state = "none"
                why = "other"
            case .limited(let r):
                state = "limited"
                switch r {
                case .excessiveMotion:
                    reason = "Move the phone slower"
                    why = "motion"
                case .insufficientFeatures:
                    reason = "Point at the grass"
                    why = "features"
                case .initializing:
                    reason = "Starting up. Move the phone a little"
                    why = "init"
                case .relocalizing:
                    reason = "Finding its place again"
                    why = "reloc"
                @unknown default:
                    reason = "Hold steady"
                    why = "other"
                }
            }
            // how bright the camera finds the scene (about 1000 = well lit): tracking needs light
            let light = Double(frame.lightEstimate?.ambientIntensity ?? -1)
            let fwd = -SIMD3<Float>(m.columns.2.x, m.columns.2.y, m.columns.2.z)
            let pitchDown = asin(max(-1, min(1, -fwd.y))) * 180 / .pi
            let meshes = frame.anchors.filter { $0 is ARMeshAnchor }.count
            let cp = simd_mul(deltaInv, SIMD4<Float>(m.columns.3.x, m.columns.3.y, m.columns.3.z, 1))
            // where the camera points, in the pinned scene frame (east, north): for the scan map's arrow
            let fw = simd_mul(deltaInv, SIMD4<Float>(-m.columns.2.x, -m.columns.2.y, -m.columns.2.z, 0))
            let drift = pinDrift
            var st: [String: Any] = [
                "tracking": state, "reason": reason, "lidar": hasLidar, "meshes": meshes,
                "e": Double(cp.x), "n": Double(-cp.z), "u": Double(cp.y),
                "pitchDown": Double(pitchDown), "drift": Double(drift), "pinned": pinAnchor != nil,
                "fe": Double(fw.x), "fn": Double(-fw.z),
                "why": why, "epoch": mapEpoch, "light": light, "carried": carried, "lost": lostCount,
                "relocalized": relocalized, "looking": looking,
                "tip": Double(simd_length(pinTip)),
            ]
            // the scan's anchors, where ARKit has them now (in the scene)
            st["locks"] = lockList(frame)
            // (the drift project, phase B) the camera's clock; how well ARKit says it knows the place
            // (0 not at all, 1 limited, 2 extending, 3 mapped); how many points it is holding on to;
            // and the sudden steps of its own position so far, with the last few
            st["t"] = t
            st["mapping"] = frame.worldMappingStatus.rawValue
            st["feat"] = frame.rawFeaturePoints?.points.count ?? -1
            st["steps"] = stepCount
            st["stepList"] = stepList
            notifyListeners("status", data: st)
        }

        guard detectOn, !encoding, t - lastFrameT > (fastFrames ? 0.06 : 0.3) else { return }
        lastFrameT = t
        encoding = true
        frameId += 1
        let id = frameId
        cams.append((id: id, cam: frame.camera))
        if cams.count > 60 { cams.removeFirst() }

        // upright (portrait) copy of the camera picture, ~720 px wide
        let img = CIImage(cvPixelBuffer: frame.capturedImage).oriented(.right)
        let scale = (fastFrames ? 360.0 : 720.0) / img.extent.width
        let small = img.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let w = Int(small.extent.width.rounded())
        let h = Int(small.extent.height.rounded())
        let ctx = ci
        DispatchQueue.global(qos: .userInitiated).async {
            let data = ctx.jpegRepresentation(of: small, colorSpace: CGColorSpaceCreateDeviceRGB(), options: [:])
            DispatchQueue.main.async {
                self.encoding = false
                guard let d = data, self.sceneView != nil else { return }
                self.notifyListeners("frame", data: ["id": id, "w": w, "h": h, "t": t, "jpeg": d.base64EncodedString()])
            }
        }
    }

    // MARK: pixel → ground

    private func num(_ v: Any?) -> Double { return (v as? NSNumber)?.doubleValue ?? 0 }

    /// A point in ARKit's world → east/north/up in the pinned scene frame.
    private func enu(_ p: SIMD3<Float>, approx: Bool) -> [String: Any] {
        let s = simd_mul(deltaInv, SIMD4<Float>(p.x, p.y, p.z, 1))
        return ["e": Double(s.x), "n": Double(-s.z), "u": Double(s.y), "approx": approx]
    }

    /// The same move with its tip left out: turned about the vertical only, and `p` (the anchor's spot
    /// in the scene) still taken exactly where `m` takes it. ARKit's world is level by gravity; an
    /// anchor it has corrected need not be. Taken whole, as until 0.14.14, the anchor's tip went into
    /// every height and slope the web layer was given: -0.6 to +1.2 % along the putt in seven scans of
    /// one floor (19 and 20 Dec 2026). The same sum as `levelled` in src/ar/level.ts.
    static func levelTurn(_ m: simd_float4x4, holding p: SIMD4<Float>) -> simd_float4x4 {
        let yaw = atan2(m.columns.2.x - m.columns.0.z, m.columns.0.x + m.columns.2.z)
        let cy = cos(yaw)
        let sy = sin(yaw)
        var d = matrix_identity_float4x4
        d.columns.0 = SIMD4<Float>(cy, 0, -sy, 0)
        d.columns.2 = SIMD4<Float>(sy, 0, cy, 0)
        let to = simd_mul(m, p)
        let at = simd_mul(d, p)
        d.columns.3 = SIMD4<Float>(to.x - at.x, to.y - at.y, to.z - at.z, 1)
        return d
    }

    /// Pin the scene to the real ground with an anchor at a spot given in scene metres. `move`: pin
    /// it here instead of where it was (each putt is pinned at its own ball, so ARKit's corrections
    /// turn about the putt being read, not about a spot across the green). The scene frame itself
    /// carries on unchanged: only what it follows changes.
    @objc func pin(_ call: CAPPluginCall) {
        let e = Float(call.getDouble("e") ?? 0)
        let n = Float(call.getDouble("n") ?? 0)
        let u = Float(call.getDouble("u") ?? 0)
        let move = call.getBool("move") ?? false
        let level = call.getBool("level") ?? true
        DispatchQueue.main.async {
            guard let v = self.sceneView else { call.reject("AR isn't running"); return }
            self.keepLevel = level
            if let old = self.pinAnchor {
                if !move { call.resolve(["pinned": true, "new": false]); return }
                v.session.remove(anchor: old)
            }
            var t = matrix_identity_float4x4
            t.columns.3 = SIMD4<Float>(e, u, -n, 1)
            // where that spot is in ARKit's world right now (before the first pin the scene frame is the world)
            let world = simd_mul(self.delta, t)
            let a = ARAnchor(name: "tapin-pin", transform: world)
            v.session.add(anchor: a)
            self.pinAnchor = a
            self.pin0 = t
            self.pinWorld0 = SIMD3<Float>(world.columns.3.x, world.columns.3.y, world.columns.3.z)
            self.pinDrift = 0
            self.pinTip = SIMD2<Float>(0, 0)
            call.resolve(["pinned": true, "new": true])
        }
    }

    /// The whole-green scan (0.14.5): an anchor of ARKit's own on this spot of the scene, under this
    /// name (a new one takes the old one's place). Nothing is pinned to it: its place is only
    /// reported, in every status (`locks`).
    @objc func anchorAt(_ call: CAPPluginCall) {
        guard let id = call.getString("id") else { call.reject("Which lock?"); return }
        let e = Float(call.getDouble("e") ?? 0)
        let n = Float(call.getDouble("n") ?? 0)
        let u = Float(call.getDouble("u") ?? 0)
        DispatchQueue.main.async {
            guard let v = self.sceneView else { call.reject("AR isn't running"); return }
            if let old = self.locks[id] { v.session.remove(anchor: old.anchor) }
            var t = matrix_identity_float4x4
            t.columns.3 = SIMD4<Float>(e, u, -n, 1)
            let a = ARAnchor(name: "tapin-lock-\(id)", transform: simd_mul(self.delta, t))
            v.session.add(anchor: a)
            self.locks[id] = (anchor: a, epoch: self.mapEpoch)
            call.resolve(["locked": true, "epoch": self.mapEpoch])
        }
    }

    /// The whole-green scan (0.14.5): after an interruption, look for the map it had (on) instead of
    /// starting a new one (see `relocalizeOn`). Off again when AR stops.
    @objc func relocalize(_ call: CAPPluginCall) {
        let on = call.getBool("on") ?? false
        DispatchQueue.main.async {
            self.relocalizeOn = on
            self.relocSince = 0
            call.resolve(["on": on])
        }
    }

    /// Take the scan's anchors away: the one named, or all of them.
    @objc func anchorClear(_ call: CAPPluginCall) {
        let id = call.getString("id")
        DispatchQueue.main.async {
            let v = self.sceneView
            for (k, l) in self.locks where id == nil || k == id {
                v?.session.remove(anchor: l.anchor)
                self.locks[k] = nil
            }
            call.resolve()
        }
    }

    /// Rough ground height: look 45° down in front of the camera.
    private func groundY(_ session: ARSession, cam: ARCamera) -> Float {
        let m = cam.transform
        let origin = SIMD3<Float>(m.columns.3.x, m.columns.3.y, m.columns.3.z)
        var f = SIMD3<Float>(-m.columns.2.x, 0, -m.columns.2.z)
        if simd_length(f) < 1e-4 { f = SIMD3<Float>(0, 0, -1) }
        let dir = simd_normalize(simd_normalize(f) + SIMD3<Float>(0, -1, 0))
        let q = ARRaycastQuery(origin: origin, direction: dir, allowing: .estimatedPlane, alignment: .any)
        if let r = session.raycast(q).first {
            let y = r.worldTransform.columns.3.y
            if y < origin.y - 0.2 && y > origin.y - 3 { return y }
        }
        return origin.y - 1.4
    }

    /// Where the ray through `pt` (in a `size` portrait viewport of `cam`) meets the ground.
    private func hit(_ session: ARSession, cam: ARCamera, pt: CGPoint, size: CGSize, ground: Float) -> [String: Any]? {
        let m = cam.transform
        let origin = SIMD3<Float>(m.columns.3.x, m.columns.3.y, m.columns.3.z)
        var plane = matrix_identity_float4x4
        plane.columns.3 = SIMD4<Float>(0, ground, 0, 1)
        guard let flat = cam.unprojectPoint(pt, ontoPlane: plane, orientation: .portrait, viewportSize: size) else { return nil }
        let toFlat = flat - origin
        let far = simd_length(toFlat)
        if far < 0.05 || far > 60 { return nil }
        // the plane must be in front of the camera
        let fwd = -SIMD3<Float>(m.columns.2.x, m.columns.2.y, m.columns.2.z)
        if simd_dot(toFlat, fwd) <= 0 { return nil }
        let dir = toFlat / far
        let q = ARRaycastQuery(origin: origin, direction: dir, allowing: .estimatedPlane, alignment: .any)
        if let r = session.raycast(q).first {
            let c = r.worldTransform.columns.3
            let p = SIMD3<Float>(c.x, c.y, c.z)
            let d = simd_distance(p, origin)
            // accept a depth hit unless it's wildly off the ground guess (a person, a bag, the flag)
            if d > 0.05 && d < 60 && abs(p.y - ground) < max(0.35, 0.08 * d) { return enu(p, approx: false) }
        }
        return enu(flat, approx: true)
    }

    @objc func locate(_ call: CAPPluginCall) {
        let id = call.getInt("id") ?? -1
        let w = call.getDouble("w") ?? 0
        let h = call.getDouble("h") ?? 0
        let pts = (call.getArray("points") ?? []).compactMap { $0 as? JSObject }
        DispatchQueue.main.async {
            guard let v = self.sceneView else { call.reject("AR isn't running"); return }
            guard w > 0, h > 0, let cam = self.cams.first(where: { $0.id == id })?.cam else { call.reject("That frame is too old"); return }
            let size = CGSize(width: w, height: h)
            let ground = self.groundY(v.session, cam: cam)
            var out: [Any] = []
            for p in pts {
                let pt = CGPoint(x: self.num(p["x"]), y: self.num(p["y"]))
                if let r = self.hit(v.session, cam: cam, pt: pt, size: size, ground: ground) { out.append(r) } else { out.append(NSNull()) }
            }
            let cm = cam.transform.columns.3
            call.resolve(["points": out, "origin": self.enu(SIMD3<Float>(cm.x, cm.y, cm.z), approx: false)])
        }
    }

    /// A tap on the screen (web-view points) → the spot on the ground.
    @objc func tap(_ call: CAPPluginCall) {
        let x = call.getDouble("x") ?? 0
        let y = call.getDouble("y") ?? 0
        DispatchQueue.main.async {
            guard let v = self.sceneView, let frame = v.session.currentFrame else { call.reject("AR isn't running"); return }
            let pt = CGPoint(x: x, y: y)
            let ground = self.groundY(v.session, cam: frame.camera)
            let m = frame.camera.transform
            let origin = SIMD3<Float>(m.columns.3.x, m.columns.3.y, m.columns.3.z)
            // the ground first (horizontal), then anything; a hit far off the ground height is a
            // flagstick, a leg or a wrong plane guess, so it is skipped
            for align in [ARRaycastQuery.TargetAlignment.horizontal, ARRaycastQuery.TargetAlignment.any] {
                guard let q = v.raycastQuery(from: pt, allowing: .estimatedPlane, alignment: align) else { continue }
                for r in v.session.raycast(q) {
                    let c = r.worldTransform.columns.3
                    let p = SIMD3<Float>(c.x, c.y, c.z)
                    let d = simd_distance(p, origin)
                    if d > 0.05 && d < 60 && abs(p.y - ground) < max(0.25, 0.06 * d) {
                        call.resolve(["point": self.enu(p, approx: false), "origin": self.enu(origin, approx: false)])
                        return
                    }
                }
            }
            var plane = matrix_identity_float4x4
            plane.columns.3 = SIMD4<Float>(0, ground, 0, 1)
            if let flat = frame.camera.unprojectPoint(pt, ontoPlane: plane, orientation: .portrait, viewportSize: v.bounds.size) {
                call.resolve(["point": self.enu(flat, approx: true), "origin": self.enu(origin, approx: false)])
            } else {
                call.resolve(["point": NSNull()])
            }
        }
    }

    /// Spots in the scene (metres) → pixels of a camera frame: the reverse of `locate`. Null for a
    /// spot behind the camera.
    @objc func project(_ call: CAPPluginCall) {
        let id = call.getInt("id") ?? -1
        let w = call.getDouble("w") ?? 0
        let h = call.getDouble("h") ?? 0
        let pts = (call.getArray("points") ?? []).compactMap { $0 as? JSObject }
        DispatchQueue.main.async {
            guard self.sceneView != nil else { call.reject("AR isn't running"); return }
            guard w > 0, h > 0, let cam = self.cams.first(where: { $0.id == id })?.cam else { call.reject("That frame is too old"); return }
            let size = CGSize(width: w, height: h)
            let m = cam.transform
            let origin = SIMD3<Float>(m.columns.3.x, m.columns.3.y, m.columns.3.z)
            let fwd = -SIMD3<Float>(m.columns.2.x, m.columns.2.y, m.columns.2.z)
            var out: [Any] = []
            for p in pts {
                let sp = SIMD4<Float>(Float(self.num(p["e"])), Float(self.num(p["u"])), -Float(self.num(p["n"])), 1)
                let wv = simd_mul(self.delta, sp)
                let wp = SIMD3<Float>(wv.x, wv.y, wv.z)
                if simd_dot(wp - origin, fwd) <= 0.05 { out.append(NSNull()); continue }
                let q = cam.projectPoint(wp, orientation: .portrait, viewportSize: size)
                out.append(["x": Double(q.x), "y": Double(q.y)])
            }
            call.resolve(["points": out, "origin": self.enu(origin, approx: false)])
        }
    }

    // MARK: LiDAR mesh → height grid

    @objc func heights(_ call: CAPPluginCall) {
        let e0 = Float(call.getDouble("e0") ?? 0)
        let n0 = Float(call.getDouble("n0") ?? 0)
        let e1 = Float(call.getDouble("e1") ?? 0)
        let n1 = Float(call.getDouble("n1") ?? 0)
        let cell = Float(max(0.05, call.getDouble("cell") ?? 0.1))
        DispatchQueue.main.async {
            guard let v = self.sceneView, let frame = v.session.currentFrame else { call.reject("AR isn't running"); return }
            let anchors = frame.anchors.compactMap { $0 as? ARMeshAnchor }
            let toScene = self.deltaInv
            DispatchQueue.global(qos: .userInitiated).async {
                let r = ArPuttPlugin.grid(anchors: anchors, e0: e0, n0: n0, e1: e1, n1: n1, cell: cell, toScene: toScene)
                DispatchQueue.main.async {
                    if let r = r { call.resolve(r) } else { call.reject("That area is too big to read") }
                }
            }
        }
    }

    /// One LiDAR picture of the ground in front of the phone: this camera frame's depth alone, not
    /// ARKit's mesh. The mesh is ARKit's own blend of everything it has seen, laid down in a map
    /// that drifts over a long walk; a single depth frame is one rigid snapshot, good to
    /// millimetres within itself, and levelled by gravity (which doesn't drift). The web layer
    /// takes slopes from it (src/ar/slopeScan.ts). Returned: a square grid of mean heights round
    /// the camera in the scene frame, the spread of the depth points inside each cell (something
    /// standing on the turf shows as a large spread), and where the camera was.
    @objc func depth(_ call: CAPPluginCall) {
        let cell = Float(max(0.05, min(0.5, call.getDouble("cell") ?? 0.1)))
        let reach = Float(max(1.0, min(5.0, call.getDouble("reach") ?? 3.6)))
        let minConf = UInt8(max(0, min(2, call.getInt("minConf") ?? 1)))
        // (the whole-green scan asks for its anchors with each picture: where ARKit has them at this very frame)
        let wantLocks = call.getBool("locks") ?? false
        DispatchQueue.main.async {
            guard let v = self.sceneView, let frame = v.session.currentFrame else { call.reject("AR isn't running"); return }
            var tracking = "limited"
            if case .normal = frame.camera.trackingState { tracking = "normal" }
            let camNow = simd_mul(self.deltaInv, frame.camera.transform).columns.3
            // (no depth in this frame, as happens for a moment now and then: an empty picture, not an error)
            // (the drift project, phase B) with every picture: which of the phone's maps it is in, how
            // well ARKit says it knows the place, how many points it holds on to, and its sudden steps so far
            let mapNo = self.mapEpoch
            let mapping = frame.worldMappingStatus.rawValue
            let feat = frame.rawFeaturePoints?.points.count ?? -1
            let stepsNow = self.stepCount
            let empty: [String: Any] = [
                "cell": Double(cell), "nx": 0, "ny": 0, "e0": Double(camNow.x), "n0": Double(-camNow.z),
                "heights": [Any](), "spread": [Any](),
                "cam": ["e": Double(camNow.x), "n": Double(-camNow.z), "u": Double(camNow.y)],
                "fe": 0.0, "fn": 0.0, "fu": 0.0, "t": frame.timestamp, "tracking": tracking,
                "w": 0, "h": 0, "used": 0, "total": 0, "high": 0,
                "epoch": mapNo, "mapping": mapping, "feat": feat, "steps": stepsNow,
            ]
            guard let dd = frame.sceneDepth else { call.resolve(empty); return }
            let depthMap = dd.depthMap
            guard CVPixelBufferGetPixelFormatType(depthMap) == kCVPixelFormatType_DepthFloat32 else { call.reject("Unexpected depth format"); return }
            let toScene = simd_mul(self.deltaInv, frame.camera.transform)
            let K = frame.camera.intrinsics
            let res = frame.camera.imageResolution
            let w = CVPixelBufferGetWidth(depthMap)
            let h = CVPixelBufferGetHeight(depthMap)
            guard w > 8, h > 8, res.width > 0, res.height > 0 else { call.reject("Empty depth frame"); return }
            // the camera's intrinsics are for the full picture: scale them to the depth map
            let sx = Float(w) / Float(res.width)
            let sy = Float(h) / Float(res.height)
            let fx = K[0][0] * sx
            let fy = K[1][1] * sy
            let cx = K[2][0] * sx
            let cy = K[2][1] * sy
            guard fx > 1, fy > 1 else { call.reject("Bad camera intrinsics"); return }
            // (the recording, when on: this depth picture as the sensor gave it; nothing below changes)
            if let r = self.diag {
                self.diagDepth(r, frame: frame, depthMap: depthMap, conf: dd.confidenceMap, w: w, h: h, k: [fx, fy, cx, cy], toScene: toScene)
                // (the phone's smoothed depth of the same frame beside it, one picture in five, when the session has it on)
                self.diagDepthN += 1
                if self.diagDepthN % 5 == 0, let sm = frame.smoothedSceneDepth,
                   CVPixelBufferGetPixelFormatType(sm.depthMap) == kCVPixelFormatType_DepthFloat32,
                   CVPixelBufferGetWidth(sm.depthMap) == w, CVPixelBufferGetHeight(sm.depthMap) == h {
                    self.diagDepth(r, frame: frame, depthMap: sm.depthMap, conf: sm.confidenceMap, w: w, h: h, k: [fx, fy, cx, cy], toScene: toScene, smooth: true)
                }
            }
            let camP = toScene.columns.3
            // a square grid round the camera, on the scene's own lattice (so pictures line up)
            let half = Int((reach / cell).rounded(.up))
            let n = 2 * half + 1
            let ce = (camP.x / cell).rounded() * cell
            let cn = (-camP.z / cell).rounded() * cell
            var sum = [Float](repeating: 0, count: n * n)
            var sq = [Float](repeating: 0, count: n * n)
            var cnt = [Int32](repeating: 0, count: n * n)
            var used = 0
            var high = 0
            var total = 0
            CVPixelBufferLockBaseAddress(depthMap, .readOnly)
            let conf = dd.confidenceMap
            if let c = conf { CVPixelBufferLockBaseAddress(c, .readOnly) }
            if let base = CVPixelBufferGetBaseAddress(depthMap) {
                let rowBytes = CVPixelBufferGetBytesPerRow(depthMap)
                var cBase: UnsafeMutableRawPointer? = nil
                var cRow = 0
                if let c = conf, CVPixelBufferGetWidth(c) == w, CVPixelBufferGetHeight(c) == h {
                    cBase = CVPixelBufferGetBaseAddress(c)
                    cRow = CVPixelBufferGetBytesPerRow(c)
                }
                let reach2 = reach * reach
                for vy in 0..<h {
                    let row = base.advanced(by: vy * rowBytes).assumingMemoryBound(to: Float32.self)
                    let crow = cBase?.advanced(by: vy * cRow).assumingMemoryBound(to: UInt8.self)
                    for ux in 0..<w {
                        let d = row[ux]
                        // (NaN fails this test too)
                        if !(d > 0.2 && d < 6.0) { continue }
                        total += 1
                        if let cr = crow {
                            let cv = cr[ux]
                            if cv >= 2 { high += 1 }
                            if cv < minConf { continue }
                        }
                        // pixel → camera space (x right, y up, z towards the viewer) → scene.
                        // (A depth pixel stands for the middle of the square it covers, half a
                        //  pixel in from its corner. Left out, as it was in 0.13.0, the whole
                        //  picture is tipped by about 0.14°: a quarter of a percent of slope.)
                        let xc = (Float(ux) + 0.5 - cx) * d / fx
                        let yc = -(Float(vy) + 0.5 - cy) * d / fy
                        let p = simd_mul(toScene, SIMD4<Float>(xc, yc, -d, 1))
                        let dx = p.x - camP.x
                        let dz = p.z - camP.z
                        if dx * dx + dz * dz > reach2 { continue }
                        let gi = Int(((p.x - ce) / cell).rounded()) + half
                        let gj = Int(((-p.z - cn) / cell).rounded()) + half
                        if gi < 0 || gj < 0 || gi >= n || gj >= n { continue }
                        let k = gj * n + gi
                        sum[k] += p.y
                        sq[k] += p.y * p.y
                        cnt[k] += 1
                        used += 1
                    }
                }
            }
            if let c = conf { CVPixelBufferUnlockBaseAddress(c, .readOnly) }
            CVPixelBufferUnlockBaseAddress(depthMap, .readOnly)
            // only the part of the grid with anything in it is sent (the wedge in front of the phone)
            var i0 = n, i1 = -1, j0 = n, j1 = -1
            for gj in 0..<n {
                for gi in 0..<n where cnt[gj * n + gi] >= 4 {
                    if gi < i0 { i0 = gi }
                    if gi > i1 { i1 = gi }
                    if gj < j0 { j0 = gj }
                    if gj > j1 { j1 = gj }
                }
            }
            if i1 < i0 || j1 < j0 { call.resolve(empty); return }
            let ox = i1 - i0 + 1
            let oy = j1 - j0 + 1
            var heights: [Any] = []
            var spread: [Any] = []
            heights.reserveCapacity(ox * oy)
            spread.reserveCapacity(ox * oy)
            for gj in j0...j1 {
                for gi in i0...i1 {
                    let k = gj * n + gi
                    // (a cell needs a handful of depth points to mean anything)
                    if cnt[k] >= 4 {
                        let m = sum[k] / Float(cnt[k])
                        let va = max(0, sq[k] / Float(cnt[k]) - m * m)
                        heights.append(NSNumber(value: m))
                        spread.append(NSNumber(value: va.squareRoot()))
                    } else {
                        heights.append(NSNull())
                        spread.append(NSNull())
                    }
                }
            }
            let m = frame.camera.transform
            let fw = simd_mul(self.deltaInv, SIMD4<Float>(-m.columns.2.x, -m.columns.2.y, -m.columns.2.z, 0))
            // (for the record, so a scan that doesn't check out can be studied: the camera's "right"
            //  axis, the numbers the picture was read with, and the size of the camera's own picture)
            let rt = simd_mul(self.deltaInv, SIMD4<Float>(m.columns.0.x, m.columns.0.y, m.columns.0.z, 0))
            let kk: [Double] = [Double(fx), Double(fy), Double(cx), Double(cy)]
            let im: [Double] = [Double(res.width), Double(res.height)]
            var out: [String: Any] = [
                "re": Double(rt.x), "rn": Double(-rt.z), "ru": Double(rt.y), "k": kk, "img": im,
                "cell": Double(cell), "nx": ox, "ny": oy,
                "e0": Double(ce + Float(i0 - half) * cell), "n0": Double(cn + Float(j0 - half) * cell),
                "heights": heights, "spread": spread,
                "cam": ["e": Double(camP.x), "n": Double(-camP.z), "u": Double(camP.y)],
                "fe": Double(fw.x), "fn": Double(-fw.z), "fu": Double(fw.y),
                "t": frame.timestamp, "tracking": tracking,
                "w": w, "h": h, "used": used, "total": total, "high": high,
                "epoch": mapNo, "mapping": mapping, "feat": feat, "steps": stepsNow,
            ]
            if wantLocks { out["locks"] = self.lockList(frame) }
            call.resolve(out)
        }
    }

    /// Samples every flat mesh triangle into a grid (x = east, y = north, value = up), in the pinned
    /// scene frame. Steep triangles (furniture, walls, legs, a rug's edge, the ball) are not turf:
    /// the cells under them and 15 cm around are flagged `near`, because the mesh rounds off the
    /// floor beside them ("skirts") and that rounding would read as slope.
    static func grid(anchors: [ARMeshAnchor], e0: Float, n0: Float, e1: Float, n1: Float, cell: Float, toScene: simd_float4x4) -> [String: Any]? {
        let nx = Int(((e1 - e0) / cell).rounded(.up)) + 1
        let ny = Int(((n1 - n0) / cell).rounded(.up)) + 1
        guard nx > 1, ny > 1, nx * ny <= 400_000 else { return nil }
        var sum = [Float](repeating: 0, count: nx * ny)
        var cnt = [Int32](repeating: 0, count: nx * ny)
        var steep = [UInt8](repeating: 0, count: nx * ny)
        var samples = 0
        for a in anchors {
            let M = simd_mul(toScene, a.transform)
            // skip mesh chunks nowhere near the area
            let c = M.columns.3
            if c.x < e0 - 6 || c.x > e1 + 6 || -c.z < n0 - 6 || -c.z > n1 + 6 { continue }
            let vs = a.geometry.vertices
            let fs = a.geometry.faces
            let vb = vs.buffer.contents()
            let fb = fs.buffer.contents()
            var wv = [SIMD3<Float>]()
            wv.reserveCapacity(vs.count)
            for i in 0..<vs.count {
                let p = vb.advanced(by: vs.offset + vs.stride * i).assumingMemoryBound(to: Float.self)
                let w = simd_mul(M, SIMD4<Float>(p[0], p[1], p[2], 1))
                wv.append(SIMD3<Float>(w.x, w.y, w.z))
            }
            let per = fs.indexCountPerPrimitive
            let bytes = fs.bytesPerIndex
            if per != 3 { continue }
            for t in 0..<fs.count {
                var idx = [0, 0, 0]
                for k in 0..<3 {
                    let ptr = fb.advanced(by: (t * per + k) * bytes)
                    idx[k] = bytes == 4 ? Int(ptr.assumingMemoryBound(to: UInt32.self).pointee) : Int(ptr.assumingMemoryBound(to: UInt16.self).pointee)
                }
                if idx[0] >= wv.count || idx[1] >= wv.count || idx[2] >= wv.count { continue }
                let A = wv[idx[0]], B = wv[idx[1]], C = wv[idx[2]]
                let nrm = simd_cross(B - A, C - A)
                let len = simd_length(nrm)
                if len < 1e-9 { continue }
                let flatness = abs(nrm.y) / len
                // turf: within about 20° of level. Steeper than about 45°: something standing on it.
                // In between: mesh noise or the rounded foot of something; used for neither.
                let isGround = flatness >= 0.94
                // Something standing on the turf (a bag, feet, the flagstick, the ball) is a few
                // centimetres tall at least. A small steep facet is a wrinkle in the mesh (a seam,
                // LiDAR scatter): on a real green those flagged half the ground as "beside something".
                let tall = max(A.y, max(B.y, C.y)) - min(A.y, min(B.y, C.y)) >= 0.03
                let isSteep = flatness < 0.7 && tall
                if !isGround && !isSteep { continue }
                let longest = max(simd_distance(A, B), max(simd_distance(B, C), simd_distance(A, C)))
                let n = max(1, min(16, Int((longest / (cell * 0.7)).rounded(.up))))
                for i in 0...n {
                    for j in 0...(n - i) {
                        let u = Float(i) / Float(n), w = Float(j) / Float(n)
                        let p = A + (B - A) * u + (C - A) * w
                        let gi = Int(((p.x - e0) / cell).rounded())
                        let gj = Int(((-p.z - n0) / cell).rounded())
                        if gi < 0 || gj < 0 || gi >= nx || gj >= ny { continue }
                        if isSteep { steep[gj * nx + gi] = 1; continue }
                        sum[gj * nx + gi] += p.y
                        cnt[gj * nx + gi] += 1
                        samples += 1
                    }
                }
            }
        }
        // grow the steep flags by 15 cm
        let r = max(1, Int((0.15 / cell).rounded(.up)))
        var near = [Int](repeating: 0, count: nx * ny)
        for gj in 0..<ny {
            for gi in 0..<nx where steep[gj * nx + gi] == 1 {
                for dj in -r...r {
                    for di in -r...r where di * di + dj * dj <= r * r {
                        let x = gi + di, y = gj + dj
                        if x >= 0 && y >= 0 && x < nx && y < ny { near[y * nx + x] = 1 }
                    }
                }
            }
        }
        // (no per-cell counts: nothing uses them, and the scan round the cup sends ~10,000 cells a second)
        var heights: [Any] = []
        heights.reserveCapacity(nx * ny)
        for k in 0..<(nx * ny) {
            if cnt[k] > 0 { heights.append(NSNumber(value: sum[k] / Float(cnt[k]))) } else { heights.append(NSNull()) }
        }
        return ["cell": Double(cell), "nx": nx, "ny": ny, "e0": Double(e0), "n0": Double(n0), "heights": heights, "near": near, "samples": samples]
    }

    // MARK: drawing

    @objc func setScene(_ call: CAPPluginCall) {
        let lines = (call.getArray("lines") ?? []).compactMap { $0 as? JSObject }
        let markers = (call.getArray("markers") ?? []).compactMap { $0 as? JSObject }
        DispatchQueue.main.async {
            guard self.sceneView != nil else { call.reject("AR isn't running"); return }
            for n in self.root.childNodes { n.removeFromParentNode() }
            var order = 10
            for l in lines {
                if let n = self.ribbon(l) { n.renderingOrder = order; order += 1; self.root.addChildNode(n) }
            }
            for m in markers {
                let n = self.marker(m)
                n.renderingOrder = 100
                self.root.addChildNode(n)
            }
            call.resolve()
        }
    }

    private func color(_ hex: String?, alpha: Double = 1) -> UIColor {
        var s = (hex ?? "#ffffff").trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        var v: UInt64 = 0
        guard s.count == 6, Scanner(string: s).scanHexInt64(&v) else { return UIColor.white.withAlphaComponent(CGFloat(alpha)) }
        return UIColor(red: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: CGFloat(alpha))
    }

    private func flatMaterial(_ c: UIColor) -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = c
        m.isDoubleSided = true
        m.readsFromDepthBuffer = false
        m.writesToDepthBuffer = false
        return m
    }

    /// A flat ribbon lying on the turf. `pts` = [e, n, u, e, n, u, …] in metres.
    private func ribbon(_ l: JSObject) -> SCNNode? {
        let raw = (l["pts"] as? JSArray) ?? []
        let p = raw.map { self.num($0) }
        let count = p.count / 3
        guard count >= 2 else { return nil }
        let half = Float(max(0.002, num(l["width"]) / 2))
        let dash = (l["dash"] as? Bool) ?? false
        // on the turf, not above it: with no depth test nothing flickers, and a line floating even
        // a centimetre up slides against the grass as you walk around it (parallax)
        let lift: Float = 0.002
        var pos = [SIMD3<Float>]()
        for i in 0..<count { pos.append(SIMD3<Float>(Float(p[i * 3]), Float(p[i * 3 + 2]) + lift, -Float(p[i * 3 + 1]))) }
        var verts = [SCNVector3]()
        var idx = [Int32]()
        let up = SIMD3<Float>(0, 1, 0)
        for i in 0..<count {
            let a = pos[max(0, i - 1)], b = pos[min(count - 1, i + 1)]
            var d = b - a
            d.y = 0
            if simd_length(d) < 1e-6 { d = SIMD3<Float>(1, 0, 0) }
            let side = simd_normalize(simd_cross(up, simd_normalize(d))) * half
            let L = pos[i] + side, R = pos[i] - side
            verts.append(SCNVector3(L.x, L.y, L.z))
            verts.append(SCNVector3(R.x, R.y, R.z))
            if i < count - 1 && !(dash && (i / 2) % 2 == 1) {
                let k = Int32(i * 2)
                idx.append(contentsOf: [k, k + 1, k + 2, k + 1, k + 3, k + 2])
            }
        }
        guard !idx.isEmpty else { return nil }
        let geo = SCNGeometry(sources: [SCNGeometrySource(vertices: verts)], elements: [SCNGeometryElement(indices: idx, primitiveType: .triangles)])
        let alpha = l["alpha"] == nil ? 1.0 : num(l["alpha"])
        geo.materials = [flatMaterial(color(l["color"] as? String, alpha: alpha))]
        return SCNNode(geometry: geo)
    }

    /// kind: "ring" (flat circle), "disc", "post" (a pole with a ball on top). Optional label.
    private func marker(_ m: JSObject) -> SCNNode {
        let node = SCNNode()
        node.simdPosition = SIMD3<Float>(Float(num(m["e"])), Float(num(m["u"])), -Float(num(m["n"])))
        let kind = (m["kind"] as? String) ?? "ring"
        let r = CGFloat(max(0.01, num(m["r"])))
        let c = color(m["color"] as? String)
        var top: Float = 0.06
        if kind == "post" {
            let hgt = CGFloat(max(0.05, num(m["h"])))
            let pole = SCNNode(geometry: SCNCylinder(radius: 0.006, height: hgt))
            pole.geometry?.materials = [flatMaterial(c)]
            pole.position = SCNVector3(0, Float(hgt) / 2, 0)
            let ball = SCNNode(geometry: SCNSphere(radius: r))
            ball.geometry?.materials = [flatMaterial(c)]
            ball.position = SCNVector3(0, Float(hgt), 0)
            let foot = SCNNode(geometry: SCNCylinder(radius: r, height: 0.003))
            foot.geometry?.materials = [flatMaterial(c)]
            foot.position = SCNVector3(0, 0.003, 0)
            node.addChildNode(pole)
            node.addChildNode(ball)
            node.addChildNode(foot)
            top = Float(hgt) + Float(r) + 0.03
        } else if kind == "disc" {
            let d = SCNNode(geometry: SCNCylinder(radius: r, height: 0.003))
            d.geometry?.materials = [flatMaterial(c)]
            d.position = SCNVector3(0, 0.003, 0)
            node.addChildNode(d)
        } else {
            let t = SCNNode(geometry: SCNTorus(ringRadius: r, pipeRadius: 0.006))
            t.geometry?.materials = [flatMaterial(c)]
            t.position = SCNVector3(0, 0.004, 0)
            node.addChildNode(t)
        }
        if let text = m["label"] as? String, !text.isEmpty {
            let g = SCNText(string: text, extrusionDepth: 0)
            g.font = UIFont.systemFont(ofSize: 10, weight: .heavy)
            g.flatness = 0.2
            g.materials = [flatMaterial(c)]
            let tn = SCNNode(geometry: g)
            let (lo, hi) = g.boundingBox
            tn.pivot = SCNMatrix4MakeTranslation((lo.x + hi.x) / 2, lo.y, 0)
            let s = Float(max(0.002, num(m["labelSize"]) / 10))
            tn.scale = SCNVector3(s, s, s)
            let holder = SCNNode()
            holder.position = SCNVector3(0, top, 0)
            holder.constraints = [SCNBillboardConstraint()]
            holder.addChildNode(tn)
            node.addChildNode(holder)
        }
        return node
    }
}
