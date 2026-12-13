import Foundation

/// Sudden steps of the phone's own position (the drift project, phase B).
///
/// The phone's map of the world drifts as it is walked. When the phone notices (it sees something
/// it saw before) it takes the drift back all at once: between camera frames a sixtieth of a second
/// apart, where it says the camera is moves by centimetres, with tracking "normal" throughout. On
/// Ryan's carpet (12 Dec 2026) one scan had four, of 8 to 22 cm. Until now nothing saw them.
///
/// The rule is written out in src/ar/steps.ts, which is the same rule for a recording's pose stream.
/// Seeing one: a frame's move is set against the move of the frame before; more than a hand can
/// change its speed by (30 m/s²) plus 1.2 cm is a step beginning. Sizing it: the phone eases a step
/// in over a few frames, so the step is everything from the frame before the first big one to two
/// frames after the last, less what the hand itself did meanwhile (its speed just before and just
/// after, taken as changing evenly between).
///
/// Nothing here uses ARKit: the plugin hands over plain numbers, so this file is built and tested
/// on its own (tests/swift/steps-driver.swift).
struct StepWatch {
    /// a frame's move may differ from the last by this, whatever the hand does, m
    static let minM: Float = 0.012
    /// the most a hand changes its speed, m/s²
    static let acc: Float = 30
    /// from the first big frame to the last; anything longer is the phone really being thrown about
    static let maxFrames = 8
    /// frames further apart than this aren't set against each other (pictures stopped), s
    static let gapS: Double = 0.1
    /// frames counted into a step before the first big one and after the last; then how many more before the hand's speed is read again
    static let lead = 1
    static let tail = 2
    static let after = 2
    /// frames kept to work a step out from
    static let keepFrames = 40

    struct Step {
        /// the camera's clock at the last clean frame before the step, and at the first clean one after
        var t0: Double
        var t: Double
        /// how far the phone's idea of where it is moved, beyond its own motion (ARKit's world: x, y up, z), m
        var dx: Float
        var dy: Float
        var dz: Float
        /// how far it turned about the vertical, beyond its own turning, radians
        var yaw: Float
        /// its big frames, first to last
        var frames: Int
        /// it went on past `maxFrames`: not a clean step
        var long: Bool
        var m: Float { return (dx * dx + dy * dy + dz * dz).squareRoot() }
    }

    /// one camera frame: when, where, how far the camera has turned about the vertical in all, and
    /// the two rows of its attitude the turn is read from
    private struct Frame {
        var t: Double
        var x: Float
        var y: Float
        var z: Float
        var yaw: Float
        var r0: (Float, Float, Float)
        var r2: (Float, Float, Float)
    }
    private struct Vel {
        var x: Float
        var y: Float
        var z: Float
        var w: Float
        var t: Double
    }

    private var buf: [Frame] = []
    /// frames taken so far (the newest is frame n − 1)
    private var n = 0
    /// a step under way: its first and last big frames
    private var ev: (first: Int, last: Int)?

    mutating func reset() {
        buf.removeAll(keepingCapacity: true)
        ev = nil
    }

    private func has(_ i: Int) -> Bool { return i >= n - buf.count && i < n }
    private func at(_ i: Int) -> Frame { return buf[i - (n - buf.count)] }
    /// the speed over frame i (from the frame before it), and when (the middle of it)
    private func vel(_ i: Int) -> Vel {
        let a = at(i - 1)
        let b = at(i)
        let dt = Float(b.t - a.t)
        return Vel(x: (b.x - a.x) / dt, y: (b.y - a.y) / dt, z: (b.z - a.z) / dt, w: (b.yaw - a.yaw) / dt, t: (a.t + b.t) / 2)
    }

    /// The step from the last clean frame before `first` to frame `to`, less the hand's own motion between.
    private func size(first: Int, last: Int, to: Int, long: Bool) -> Step {
        let from = first - StepWatch.lead - 1
        let a = at(from)
        let b = at(to)
        let T = Float(b.t - a.t)
        // the hand's speed across the step: read just before and just after, changing evenly between
        let vb: Vel? = has(from - 1) ? vel(from) : nil
        let va: Vel? = has(to + StepWatch.after) ? vel(to + StepWatch.after) : nil
        var v = Vel(x: 0, y: 0, z: 0, w: 0, t: 0)
        if let p = vb, let q = va {
            let f = Float(((a.t + b.t) / 2 - p.t) / (q.t - p.t))
            v = Vel(x: p.x + (q.x - p.x) * f, y: p.y + (q.y - p.y) * f, z: p.z + (q.z - p.z) * f, w: p.w + (q.w - p.w) * f, t: 0)
        } else if let p = vb {
            v = p
        } else if let q = va {
            v = q
        }
        return Step(t0: a.t, t: b.t, dx: b.x - a.x - v.x * T, dy: b.y - a.y - v.y * T, dz: b.z - a.z - v.z * T,
                    yaw: b.yaw - a.yaw - v.w * T, frames: last - first + 1, long: long)
    }

    /// One camera frame: its time, where the camera is, and two rows of its attitude (`r0`: the x
    /// parts of its three axes; `r2`: the z parts). Returns a step that has just ended, or nil. (A
    /// step is told four frames after its last big one: the hand's speed after it is needed to size it.)
    mutating func update(t: Double, x: Float, y: Float, z: Float, r0: (Float, Float, Float), r2: (Float, Float, Float)) -> Step? {
        // (pictures stopped: nothing to set this frame against, and a step under way can't be sized)
        if let was = buf.last, !(t - was.t > 0) || t - was.t > StepWatch.gapS { reset() }
        var yaw: Float = 0
        if let p = buf.last {
            // the turn about the vertical since the frame before: R = Rb · Raᵀ, atan2(R02 − R20, R00 + R22)
            let r02 = r0.0 * p.r2.0 + r0.1 * p.r2.1 + r0.2 * p.r2.2
            let r20 = r2.0 * p.r0.0 + r2.1 * p.r0.1 + r2.2 * p.r0.2
            let r00 = r0.0 * p.r0.0 + r0.1 * p.r0.1 + r0.2 * p.r0.2
            let r22 = r2.0 * p.r2.0 + r2.1 * p.r2.1 + r2.2 * p.r2.2
            yaw = p.yaw + Float(atan2(Double(r02 - r20), Double(r00 + r22)))
        }
        buf.append(Frame(t: t, x: x, y: y, z: z, yaw: yaw, r0: r0, r2: r2))
        if buf.count > StepWatch.keepFrames { buf.removeFirst() }
        let i = n
        n += 1
        if !has(i - 2) { return nil }
        let c = at(i)
        let b = at(i - 1)
        let dt = Float(c.t - b.t)
        let lim = StepWatch.minM + StepWatch.acc * dt * dt
        func out(_ v: Vel) -> Float {
            let ex = c.x - b.x - v.x * dt
            let ey = c.y - b.y - v.y * dt
            let ez = c.z - b.z - v.z * dt
            return (ex * ex + ey * ey + ez * ez).squareRoot()
        }
        guard let e = ev else {
            if out(vel(i - 1)) > lim { ev = (first: i, last: i) }
            return nil
        }
        // a step under way: is this frame part of it too? (against the speed before it began)
        let before = e.first - StepWatch.lead - 1
        if out(has(before - 1) ? vel(before) : vel(e.first - 1)) > lim {
            ev = (first: e.first, last: i)
            if i - e.first + 1 > StepWatch.maxFrames {
                let s = size(first: e.first, last: i, to: i, long: true)
                reset()
                return s
            }
            return nil
        }
        if i < e.last + StepWatch.tail + StepWatch.after { return nil }
        ev = nil
        return size(first: e.first, last: e.last, to: e.last + StepWatch.tail, long: false)
    }
}
