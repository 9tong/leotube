import CoreGraphics
import QuartzCore
import simd

/// A camera looking down at an object on a table: turned about the vertical,
/// tilted down by `elevation`, with a parallel projection onto a stage of
/// `size` points (y down). The object's units: x right, y towards the front,
/// z up. The render scripts use the same numbers.
struct ObliqueCamera {
    let size: CGSize
    let zoom: Double
    /// The point of the object at the stage's centre.
    let sceneCenter: SIMD3<Double>
    /// Across the stage, down it, and towards the camera, in the object's units.
    let axisX, axisY, axisZ: SIMD3<Double>

    init(size: CGSize, turn: Double, elevation: Double, zoom: Double, sceneCenter: SIMD3<Double>) {
        self.size = size
        self.zoom = zoom
        self.sceneCenter = sceneCenter
        axisX = SIMD3(cos(turn), -sin(turn), 0)
        axisY = SIMD3(sin(turn) * sin(elevation), cos(turn) * sin(elevation), -cos(elevation))
        axisZ = SIMD3(sin(turn) * cos(elevation), cos(turn) * cos(elevation), sin(elevation))
    }

    /// Where a point of the object lands on the stage.
    func project(_ x: CGFloat, _ y: CGFloat, _ z: CGFloat = 0) -> CGPoint {
        let q = SIMD3(Double(x), Double(y), Double(z)) - sceneCenter
        return CGPoint(x: size.width / 2 + zoom * (q * axisX).sum(), y: size.height / 2 + zoom * (q * axisY).sum())
    }

    /// How far a move in the object's units moves on the stage.
    func offset(_ dx: CGFloat, _ dy: CGFloat, _ dz: CGFloat = 0) -> CGPoint {
        let a = project(dx, dy, dz), b = project(0, 0, 0)
        return CGPoint(x: a.x - b.x, y: a.y - b.y)
    }

    /// Where a box in the object's units lands on the stage: the frames of
    /// images rendered straight onto the stage.
    func stageFrame(_ lo: SIMD3<Double>, _ hi: SIMD3<Double>, margin: Double = 6) -> CGRect {
        var a = SIMD2<Double>(repeating: .infinity), b = -a
        for i in 0..<8 {
            let p = project(CGFloat(i & 1 == 0 ? lo.x : hi.x), CGFloat(i & 2 == 0 ? lo.y : hi.y), CGFloat(i & 4 == 0 ? lo.z : hi.z))
            a = simd_min(a, SIMD2(p.x, p.y)); b = simd_max(b, SIMD2(p.x, p.y))
        }
        return CGRect(x: floor(a.x - margin), y: floor(a.y - margin), width: ceil(b.x - a.x + 2 * margin), height: ceil(b.y - a.y + 2 * margin))
    }

    /// The point of the object's plane x = `x` (or z = `z`) seen at a point of the stage.
    func unproject(_ s: CGPoint, x: Double? = nil, z: Double? = nil) -> SIMD3<Double> {
        let o = sceneCenter + Double(s.x - size.width / 2) / zoom * axisX + Double(s.y - size.height / 2) / zoom * axisY
        let t = x.map { ($0 - o.x) / axisZ.x } ?? ((z ?? 0) - o.z) / axisZ.z
        return o + t * axisZ
    }

    /// The transform for layers placed in the object's units: their x and y
    /// are its x and y, their zPosition its z. Use it as the sublayerTransform
    /// of a stage-sized, geometry-flipped layer.
    var transform: CATransform3D {
        var t = CATransform3DIdentity
        let k = zoom
        (t.m11, t.m21, t.m31) = (k * axisX.x, k * axisX.y, k * axisX.z)
        (t.m12, t.m22, t.m32) = (k * axisY.x, k * axisY.y, k * axisY.z)
        (t.m13, t.m23, t.m33) = (k * axisZ.x, k * axisZ.y, k * axisZ.z)
        // Layers turn about the stage's centre; move the scene's centre there.
        let a = SIMD3(Double(size.width / 2), Double(size.height / 2), 0) - sceneCenter
        (t.m41, t.m42, t.m43) = (k * (a * axisX).sum(), k * (a * axisY).sum(), k * (a * axisZ).sum())
        return t
    }
}
