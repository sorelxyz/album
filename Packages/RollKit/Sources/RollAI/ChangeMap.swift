import Accelerate
import Foundation

/// Finds what the model changed on purpose, when the person painted nothing. The model draws the whole picture again,
/// so every pixel is a little different; only differences that a person would see count.
enum ChangeMap {
    /// A difference below this (of 255), averaged over a few pixels, is the model's own noise.
    static let noise: Float = 4.5
    /// A real change has at least one place with this much more than the noise.
    static let clear: Float = 2.4

    /// 1 where something changed, 0 where both pictures show the same. Where `inside` is 0 the answer shows nothing, so
    /// nothing is known to be changed there.
    static func changed(photo: [Plane], answer: [Plane], inside: Plane) -> Plane {
        let width = photo[0].width, height = photo[0].height
        let long = Double(max(width, height))

        var near = Plane(width: width, height: height), middle = near, wide = near
        for channel in 0..<3 {
            let difference = (answer[channel] - photo[channel]) * inside
            near = Plane.maximum(near, difference.blurred(1.2).magnitude)
            middle = Plane.maximum(middle, difference.blurred(3).magnitude)
            wide = Plane.maximum(wide, difference.blurred(long / 90).magnitude)
        }
        // The wide view also sees a strong change that is only next to it.
        wide = Plane.minimum(wide, middle * 1.5)

        // In leaves, grass and hair the model draws other lines in the same places. That is the same picture as long as
        // both have texture there; where only one of them has some, a thing came or went.
        let photoLuma = Plane.luma(photo), answerLuma = Plane.luma(answer)
        func contrast(_ plane: Plane) -> Plane {
            let average = plane.blurred(4)
            return (plane.squared.blurred(4) - average.squared).clipped(0...65025).squareRoot
        }
        let texture = Plane.minimum(contrast(photoLuma), contrast(answerLuma))
        let limit = texture * 0.4 + noise

        // How often the difference is above its limit; a soft change of a large area counts too.
        let amount = Plane.maximum(near / limit, wide * (1 / noise))
        return grown(amount, from: clear, orWide: wide, to: 1)
    }

    /// The places above `low` that hang together with a place that is clearly changed.
    private static func grown(_ amount: Plane, from high: Float, orWide wide: Plane, to low: Float) -> Plane {
        let width = amount.width, height = amount.height
        var result = Plane(width: width, height: height)
        var open: [Int32] = []
        amount.values.withUnsafeBufferPointer { amount in
            wide.values.withUnsafeBufferPointer { wide in
                result.values.withUnsafeMutableBufferPointer { result in
                    for index in 0..<(width * height) where amount[index] > high || wide[index] > noise {
                        result[index] = 1
                        open.append(Int32(index))
                    }
                    while let last = open.popLast() {
                        let index = Int(last), x = index % width, y = index / width
                        for (dx, dy) in [(-1, 0), (1, 0), (0, -1), (0, 1)] {
                            let nx = x + dx, ny = y + dy
                            guard nx >= 0, ny >= 0, nx < width, ny < height else { continue }
                            let next = ny * width + nx
                            if result[next] == 0, amount[next] > low {
                                result[next] = 1
                                open.append(Int32(next))
                            }
                        }
                    }
                }
            }
        }
        return result
    }

    /// The changed area as one piece without small gaps, with a little room around it and a soft edge: 1 inside, 0 far
    /// from it.
    static func soft(_ changed: Plane) -> Plane {
        let unit = max(1, Int((Double(max(changed.width, changed.height)) / 250).rounded()))
        var area = changed.spread(unit * 2).spread(unit * 2, smallest: true)
        area = withoutHoles(area, smallerThan: changed.values.count / 100)
        return area.spread(unit * 2).averaged(unit).averaged(unit).clipped(0...1)
    }

    /// Fills the unchanged spots inside a changed area: where a removed thing had by chance the colour of what is there
    /// now, a piece of it would stay.
    private static func withoutHoles(_ area: Plane, smallerThan limit: Int) -> Plane {
        let width = area.width, height = area.height
        var result = area
        var seen = [Bool](repeating: false, count: width * height)
        for start in 0..<(width * height) where !seen[start] && area.values[start] == 0 {
            var piece = [start], position = 0
            seen[start] = true
            while position < piece.count {
                let index = piece[position], x = index % width, y = index / width
                position += 1
                for (dx, dy) in [(-1, 0), (1, 0), (0, -1), (0, 1)] {
                    let nx = x + dx, ny = y + dy
                    guard nx >= 0, ny >= 0, nx < width, ny < height else { continue }
                    let next = ny * width + nx
                    if !seen[next], area.values[next] == 0 {
                        seen[next] = true
                        piece.append(next)
                    }
                }
            }
            if piece.count < limit { for index in piece { result.values[index] = 1 } }
        }
        return result
    }
}
