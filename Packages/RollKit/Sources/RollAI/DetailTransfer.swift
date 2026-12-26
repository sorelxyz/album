import Accelerate
import Foundation

/// Brings the fine detail of the photo into the answer: skin, hair, leaves and grain are the camera's, light and colour
/// are the answer's.
///
/// In a small neighbourhood where both pictures show the same thing, the answer is close to `gain × photo + base`. That
/// formula, with the photo at full size, is the answer with the photo's own detail. Because the photo is the only
/// picture with edges in it, an edge that the model moved a little shows once, at its true place. Where the fine lines
/// of the two pictures do not agree, the answer stays as it is.
struct DetailTransfer: Sendable {
    /// For each channel: the photo is multiplied with this …
    var gain: [Plane]
    /// … and this is added.
    var base: [Plane]
    /// How much of the photo's detail to use: 1 where the pictures agree, 0 where the model drew something else.
    var trust: Plane

    /// Detail is what is finer than this many pixels of the grid.
    static let reach = 3.0
    /// The neighbourhood that has to agree. It is larger than `reach`, so no edge can reach into an area that is trusted.
    private static let area = 4.5
    private static let softness = 1.6

    init(photo: [Plane], answer: [Plane]) {
        let photoAverage = photo.map { $0.blurred(Self.reach) }, answerAverage = answer.map { $0.blurred(Self.reach) }

        let grain = Self.grain(Self.power(photo, average: photoAverage)), ridge = 2 * grain

        gain = []
        base = []
        var trust = Plane(width: photo[0].width, height: photo[0].height, value: 1)
        for channel in 0..<3 {
            // The same lines in both: a high correlation. Two plain areas agree too; what is left there is grain. All
            // three channels must agree: a wall can be as bright as the sky behind it.
            let here = photo[channel] - photoAverage[channel], there = answer[channel] - answerAverage[channel]
            let powerHere = here.squared.blurred(Self.area), powerThere = there.squared.blurred(Self.area)
            let lines = ((here * there).blurred(Self.area) / ((powerHere * powerThere).squareRoot + 0.05)).smoothstep(0.5, 0.78)
            let plain = Plane.maximum(powerHere, powerThere).smoothstep(6 * grain, 2 * grain)
            trust = Plane.minimum(trust, Plane.maximum(lines, plain))

            // Without the finest lines: the answer is always a little softer, and that would count as less contrast.
            let detail = photo[channel].blurred(Self.softness) - photoAverage[channel]
            let other = answer[channel].blurred(Self.softness) - answerAverage[channel]
            // In plain areas the grain follows the brightness: a photo that became darker has less of it.
            let usual = Self.brightness(of: answerAverage[channel], against: photoAverage[channel])
            let power = detail.squared.blurred(Self.area), common = (detail * other).blurred(Self.area)
            // Lines that the model drew a little elsewhere also look like less contrast.
            let missing = ((power * other.squared.blurred(Self.area)).squareRoot / (common.magnitude + 0.01)).clipped(1...1.4)
            let slope = ((common * missing + usual * ridge) / (power + ridge)).clipped(0...3)
            gain.append(slope)
            base.append(answerAverage[channel] - slope * photoAverage[channel])
        }
        self.trust = trust
    }

    static func brightness(of answer: Plane, against photo: Plane) -> Plane {
        ((answer + 8) / (photo + 8)).clipped(0.1...2)
    }

    /// The strength of the fine detail around each place, squared; the strongest channel counts.
    static func power(_ rgb: [Plane], average: [Plane]) -> Plane {
        var most = (rgb[0] - average[0]).squared
        for channel in 1..<3 { most = Plane.maximum(most, (rgb[channel] - average[channel]).squared) }
        return most.blurred(area)
    }

    /// The power of the photo's grain: that of its calmest parts.
    private static func grain(_ power: Plane) -> Float {
        let some = stride(from: 0, to: power.values.count, by: 17).map { power.values[$0] }
        let sorted = some.sorted()
        return min(max(sorted[sorted.count / 5], 0.6), 16)
    }
}
