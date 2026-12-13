import Foundation

/// The raw LiDAR recording (0.14.7): writes what the scan saw to files, as the sensor gave it.
///
/// Why: until now the web layer got only a 10 cm height grid of each LiDAR picture, and the depth
/// picture itself was gone. With the recording on (the Accuracy lab's switch), every depth picture
/// the scan uses is kept with its confidence map, the camera's pose and lens numbers, the phone's
/// pose at every camera frame, its motion sensors, and notes of what the app did. The files go
/// through the same scan engine on a computer (scripts/replay.ts), so a scan that doesn't check
/// out can be worked through again from the phone's own data.
///
/// The format is written out in src/ar/rawRec.ts, which also reads it. Nothing here uses ARKit:
/// the plugin hands over plain numbers, so this file is built and tested on its own.
///
/// A long recording is cut into parts of `partBytes` (18 MB: what can be attached to a message),
/// each whole in itself. Everything is written on its own queue; if the phone can't keep up, depth
/// pictures are dropped and counted, never the scan held up.
///
/// The drift project (phase B) adds: a camera picture about once a second (kind 5, a JPEG with its
/// pose and lens numbers, for seeing what the camera saw and for finding cups later); the phone's
/// smoothed depth picture beside the raw one now and then (kind 6, laid out as a depth picture);
/// and, when the recording stops, a note of what was kept and what was dropped.
final class DiagRecorder {
    static let magic = "TPINREC1"
    /// one unit of a kept depth value, metres
    static let depthUnit = 0.0001

    /// One depth picture and what goes with it.
    struct Depth {
        var t: Double
        var w: Int
        var h: Int
        /// 0 none, 1 limited, 2 normal; why it's limited (0 none, 1 starting, 2 finding its place, 3 moving too fast, 4 too little to see, 5 other); ARKit's world-mapping status
        var tracking: UInt8
        var reason: UInt8
        var mapping: UInt8
        var epoch: Int32
        /// fx, fy, cx, cy in depth pixels; the camera picture's width and height; the camera's own fx, fy, cx, cy
        var k: [Float]
        var img: [Float]
        var kFull: [Float]
        /// camera → ARKit's world, and camera → the app's scene frame (4×4, by columns)
        var cam: [Float]
        var scene: [Float]
        var light: Float
        var feat: Int32
        /// depth in metres, row by row (w × h); confidence 0–2, the same size (nil: none given)
        var depth: [Float]
        var conf: [UInt8]?
    }

    let id: String
    let dir: URL
    private let partBytes: Int
    private var head: [String: Any]
    private let q = DispatchQueue(label: "tapin.diag.recorder", qos: .utility)
    // (only touched on `q`)
    private var handle: FileHandle?
    private var buf = Data()
    private var partNo = 0
    private var partSize = 0
    private var stopped = false
    // (counters: read from any thread)
    private let lock = NSLock()
    private var nBytes = 0
    private var nFrames = 0
    private var nPoses = 0
    private var nMotion = 0
    private var nNotes = 0
    private var nDropped = 0
    private var nPending = 0
    private var nCams = 0
    private var nCamsDropped = 0
    private var nCamPending = 0
    private var nSmooth = 0
    /// the latest time written (the closing note is put at it)
    private var lastT: Double = 0
    private var failed = false
    private var deflated = false

    /// nil if the folder or the first file can't be made
    init?(dir: URL, id: String, head: [String: Any], partBytes: Int = 18_000_000) {
        self.dir = dir
        self.id = id
        self.head = head
        self.partBytes = max(1_000_000, partBytes)
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) } catch { return nil }
        var ok = false
        q.sync { ok = self.openPart() }
        if !ok { return nil }
    }

    // MARK: what the plugin calls

    /// A depth picture the scan is about to use. Returns at once; packed and written on the queue.
    /// `smooth`: the phone's smoothed depth picture of the same camera frame (kept beside the raw
    /// one, never in its place; dropped first if the phone can't keep up, and not counted as a drop).
    func depth(_ f: Depth, smooth: Bool = false) {
        lock.lock()
        if nPending >= (smooth ? 3 : 6) || failed {
            if !smooth { nDropped += 1 }
            lock.unlock()
            return
        }
        nPending += 1
        lock.unlock()
        q.async {
            defer { self.lock.lock(); self.nPending -= 1; self.lock.unlock() }
            if self.stopped { return }
            let rec = DiagRecorder.depthRecord(f)
            self.count {
                if smooth { self.nSmooth += 1 } else { self.nFrames += 1 }
                if rec.deflated { self.deflated = true }
            }
            self.lastT = f.t
            self.append(kind: smooth ? 6 : 1, payload: rec.data)
            self.flush()
        }
    }

    /// A camera picture (a JPEG, as the sensor has it: not turned upright), with the lens numbers
    /// for its own size (fx, fy, cx, cy) and the camera's pose in ARKit's world and in the scene.
    func picture(t: Double, w: Int, h: Int, k: [Float], cam: [Float], scene: [Float], jpeg: Data) {
        lock.lock()
        if nCamPending >= 2 || failed { nCamsDropped += 1; lock.unlock(); return }
        nCamPending += 1
        lock.unlock()
        q.async {
            defer { self.lock.lock(); self.nCamPending -= 1; self.lock.unlock() }
            if self.stopped { return }
            var p = LE()
            p.f64(t)
            p.u16(UInt16(clamping: w)); p.u16(UInt16(clamping: h))
            for i in 0..<4 { p.f32(i < k.count ? k[i] : 0) }
            for i in 0..<16 { p.f32(i < cam.count ? cam[i] : 0) }
            for i in 0..<16 { p.f32(i < scene.count ? scene[i] : 0) }
            p.u32(UInt32(jpeg.count))
            p.d.append(jpeg)
            self.count { self.nCams += 1 }
            self.append(kind: 5, payload: p.d)
            self.flush()
        }
    }

    /// The phone's pose at a camera frame (`cam`: camera → ARKit's world, 16 numbers by columns).
    func pose(t: Double, cam: [Float], tracking: UInt8, reason: UInt8, mapping: UInt8, epoch: Int32, feat: Int32, light: Float) {
        q.async {
            if self.stopped { return }
            var p = LE()
            p.f64(t)
            for i in 0..<16 { p.f32(i < cam.count ? cam[i] : 0) }
            p.u8(tracking); p.u8(reason); p.u8(mapping); p.u8(0)
            p.i32(epoch); p.i32(feat); p.f32(light)
            self.count { self.nPoses += 1 }
            self.lastT = t
            self.append(kind: 2, payload: p.d)
        }
    }

    /// The motion sensors: attitude (x y z w), turn rate, gravity, acceleration: 13 numbers.
    func motion(t: Double, v: [Float]) {
        q.async {
            if self.stopped { return }
            var p = LE()
            p.f64(t)
            for i in 0..<13 { p.f32(i < v.count ? v[i] : 0) }
            self.count { self.nMotion += 1 }
            self.append(kind: 3, payload: p.d)
        }
    }

    /// Something the app or the plugin did, as JSON.
    func note(t: Double, json: String) {
        q.async {
            if self.stopped { return }
            var p = LE()
            p.f64(t)
            p.d.append(contentsOf: Array(json.utf8))
            self.count { self.nNotes += 1 }
            self.append(kind: 4, payload: p.d)
            self.flush()
        }
    }

    /// Everything written and the files closed. Returns what was kept.
    @discardableResult
    func stop() -> [String: Any] {
        q.sync {
            if self.stopped { return }
            // (the recording's last word: what was kept and what was dropped, so the files say it themselves)
            var p = LE()
            p.f64(self.lastT)
            p.d.append(contentsOf: Array(self.closingNote().utf8))
            self.append(kind: 4, payload: p.d)
            self.flush()
            self.closePart()
            self.stopped = true
        }
        return stats
    }

    var stats: [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return ["id": id, "bytes": nBytes, "frames": nFrames, "poses": nPoses, "motion": nMotion, "notes": nNotes,
                "dropped": nDropped, "parts": partNoSeen, "failed": failed, "deflated": deflated,
                "cams": nCams, "camsDropped": nCamsDropped, "smooth": nSmooth]
    }

    /// What was kept and what was dropped, as the note the recording ends with.
    private func closingNote() -> String {
        lock.lock(); defer { lock.unlock() }
        return "{\"k\":\"recStats\",\"by\":\"phone\",\"frames\":\(nFrames),\"poses\":\(nPoses),\"motion\":\(nMotion),\"notes\":\(nNotes),"
            + "\"dropped\":\(nDropped),\"cams\":\(nCams),\"camsDropped\":\(nCamsDropped),\"smooth\":\(nSmooth),\"parts\":\(partNoSeen)}"
    }
    private var partNoSeen = 0

    // MARK: the files (on `q`)

    private func count(_ f: () -> Void) { lock.lock(); f(); lock.unlock() }

    static func partName(id: String, part: Int) -> String {
        return "tapin-raw-\(id)-p\(part < 10 ? "0" : "")\(part).tprec"
    }

    private func openPart() -> Bool {
        partNo += 1
        let url = dir.appendingPathComponent(DiagRecorder.partName(id: id, part: partNo))
        var h = head
        h["part"] = partNo
        guard let json = try? JSONSerialization.data(withJSONObject: h) else { count { self.failed = true }; return false }
        var first = LE()
        first.d.append(contentsOf: Array(DiagRecorder.magic.utf8))
        first.u32(UInt32(json.count))
        first.d.append(json)
        guard FileManager.default.createFile(atPath: url.path, contents: first.d), let fh = try? FileHandle(forWritingTo: url) else { count { self.failed = true }; return false }
        fh.seekToEndOfFile()
        handle = fh
        partSize = first.d.count
        count { self.nBytes += first.d.count; self.partNoSeen = self.partNo }
        return true
    }

    private func closePart() {
        handle?.synchronizeFile()
        handle?.closeFile()
        handle = nil
    }

    private func append(kind: UInt8, payload: Data) {
        if failed { return }
        let size = 5 + payload.count
        // (a part that would grow past its size is closed first; a record is never split across two)
        if partSize + size > partBytes && partSize > 4096 {
            flush()
            closePart()
            if !openPart() { return }
        }
        var hd = LE()
        hd.u8(kind)
        hd.u32(UInt32(payload.count))
        buf.append(hd.d)
        buf.append(payload)
        partSize += size
        if buf.count >= 65_536 { flush() }
    }

    private func flush() {
        guard !buf.isEmpty, let fh = handle else { return }
        fh.write(buf)
        let n = buf.count
        buf.removeAll(keepingCapacity: true)
        count { self.nBytes += n }
    }

    // MARK: a depth picture, packed

    /// Depth in metres → kept values (0: none; else depth / depthUnit, 1…65535), their sum (the check) and how many there are.
    static func quantize(_ d: [Float]) -> (q: [UInt16], sum: UInt32, nValid: UInt32) {
        var q = [UInt16](repeating: 0, count: d.count)
        var sum: UInt32 = 0
        var nValid: UInt32 = 0
        for i in 0..<d.count {
            let v = Double(d[i])
            // (NaN fails this test too)
            if !(v > 0 && v < 6.5535) { continue }
            let u = min(65535.0, max(1.0, (v * 10000.0).rounded()))
            let x = UInt16(u)
            q[i] = x
            sum = sum &+ UInt32(x)
            nValid += 1
        }
        return (q, sum, nValid)
    }

    /// Kept values → the bytes written: each as its difference from what its neighbours predict
    /// (left + above − above-left), folded to a small whole number; all the low bytes, then all the high.
    static func pack(_ q: [UInt16], w: Int, h: Int) -> [UInt8] {
        let n = w * h
        var out = [UInt8](repeating: 0, count: 2 * n)
        if q.count < n { return out }
        var i = 0
        for y in 0..<h {
            for x in 0..<w {
                let a: UInt16 = x > 0 ? q[i - 1] : 0
                let b: UInt16 = y > 0 ? q[i - w] : 0
                let c: UInt16 = (x > 0 && y > 0) ? q[i - w - 1] : 0
                let r = Int16(bitPattern: q[i] &- (a &+ b &- c))
                let zz = UInt16(bitPattern: (r << 1) ^ (r >> 15))
                out[i] = UInt8(zz & 0xff)
                out[n + i] = UInt8(zz >> 8)
                i += 1
            }
        }
        return out
    }

    /// Raw DEFLATE (no header), or nil where it can't be had: the bytes are then kept as they are.
    static func deflate(_ d: Data) -> Data? {
        #if canImport(Darwin)
        if #available(iOS 13.0, macOS 10.15, *) {
            if let z = try? (d as NSData).compressed(using: .zlib) { return z as Data }
        }
        return nil
        #else
        return nil
        #endif
    }

    /// One depth picture as its record's payload (see src/ar/rawRec.ts for the layout).
    static func depthRecord(_ f: Depth) -> (data: Data, deflated: Bool) {
        let (q, sum, nValid) = quantize(f.depth)
        let packed = Data(pack(q, w: f.w, h: f.h))
        var flags: UInt8 = 0
        var dBytes = packed
        if let z = deflate(packed), z.count < packed.count { dBytes = z; flags |= 2 }
        var cBytes = Data()
        if let c = f.conf, c.count >= f.w * f.h {
            flags |= 1
            let raw = Data(c)
            if let z = deflate(raw), z.count < raw.count { cBytes = z; flags |= 4 } else { cBytes = raw }
        }
        var p = LE()
        p.f64(f.t)
        p.u16(UInt16(clamping: f.w)); p.u16(UInt16(clamping: f.h))
        p.u8(flags); p.u8(f.tracking); p.u8(f.reason); p.u8(f.mapping)
        p.i32(f.epoch)
        for i in 0..<4 { p.f32(i < f.k.count ? f.k[i] : 0) }
        for i in 0..<2 { p.f32(i < f.img.count ? f.img[i] : 0) }
        for i in 0..<4 { p.f32(i < f.kFull.count ? f.kFull[i] : 0) }
        for i in 0..<16 { p.f32(i < f.cam.count ? f.cam[i] : 0) }
        for i in 0..<16 { p.f32(i < f.scene.count ? f.scene[i] : 0) }
        p.f32(f.light)
        p.i32(f.feat)
        p.u32(sum)
        p.u32(nValid)
        p.u32(UInt32(dBytes.count))
        p.u32(UInt32(cBytes.count))
        p.d.append(dBytes)
        p.d.append(cBytes)
        return (p.d, flags & 2 != 0)
    }
}

/// Numbers written low byte first.
struct LE {
    var d = Data()
    mutating func u8(_ v: UInt8) { d.append(v) }
    mutating func u16(_ v: UInt16) { d.append(UInt8(v & 0xff)); d.append(UInt8(v >> 8)) }
    mutating func u32(_ v: UInt32) {
        d.append(UInt8(v & 0xff)); d.append(UInt8((v >> 8) & 0xff)); d.append(UInt8((v >> 16) & 0xff)); d.append(UInt8((v >> 24) & 0xff))
    }
    mutating func i32(_ v: Int32) { u32(UInt32(bitPattern: v)) }
    mutating func f32(_ v: Float) { u32(v.bitPattern) }
    mutating func f64(_ v: Double) {
        let b = v.bitPattern
        u32(UInt32(b & 0xffff_ffff)); u32(UInt32(b >> 32))
    }
}
