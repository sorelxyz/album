import CoreImage
import Foundation
import os
import RollCore
import Synchronization

/// The Core Image kernels of the mixer, the looks and the masks. `EditRenderer.warmUpImage()` runs every one of them before
/// the first photo opens.
struct EditKernels {
    /// The mixer; the first and the last step of a look.
    let mixer, look, toning: CIColorKernel
    /// What comes after the crop.
    let vignette, grain, grainOn: CIColorKernel
    /// The area of a mask, step by step.
    let areaPicture, areaLinear, areaRadial: CIColorKernel
    /// A changed picture where the area is, the picture before it elsewhere.
    let within: CIColorKernel

    /// Nil when this Mac cannot run them; every step then leaves the picture as it is.
    static let shared: EditKernels? = {
        let all = CIColorKernel.compiled([
            "rollMixer": mixerSource, "rollLook": lookSource, "rollToning": toningSource, "rollVignette": vignetteSource,
            "rollGrain": grainSource, "rollGrainOn": grainOnSource, "rollAreaPicture": areaPictureSource,
            "rollAreaLinear": areaLinearSource, "rollAreaRadial": areaRadialSource, "rollWithin": withinSource,
        ])
        guard let mixer = all["rollMixer"], let look = all["rollLook"], let toning = all["rollToning"],
              let vignette = all["rollVignette"], let grain = all["rollGrain"], let grainOn = all["rollGrainOn"],
              let areaPicture = all["rollAreaPicture"], let areaLinear = all["rollAreaLinear"],
              let areaRadial = all["rollAreaRadial"], let within = all["rollWithin"]
        else { return nil }
        return EditKernels(
            mixer: mixer, look: look, toning: toning, vignette: vignette, grain: grain, grainOn: grainOn,
            areaPicture: areaPicture, areaLinear: areaLinear, areaRadial: areaRadial, within: within)
    }()

    // MARK: Colour

    /// Colours come and go as light (linear sRGB); the tools work on sRGB numbers, where equal steps look equal. Those go on
    /// below 0 and above 1, for strong colours and for light above white.
    private static let numbers = """
        constant float3 rollLuminance = float3(0.2126, 0.7152, 0.0722);

        static float3 rollCode(float3 light) {
            float3 size = abs(light);
            return sign(light) * select(1.055 * pow(size, float3(1.0 / 2.4)) - 0.055, size * 12.92, size <= 0.0031308);
        }

        static float3 rollLight(float3 code) {
            float3 size = abs(code);
            return sign(code) * select(pow((size + 0.055) / 1.055, float3(2.4)), size / 12.92, size <= 0.04045);
        }


        """

    /// The middles of the eight colours, as Metal numbers.
    private static func degrees(_ hues: ArraySlice<MixerHue>) -> String {
        "float4(" + hues.map { "\($0.degrees)" }.joined(separator: ", ") + ")"
    }

    private static let bands = """
        // Hue in degrees, saturation 0 to 1, and the largest number of the colour. Nothing may be below 0.
        static float3 rollHSV(float3 c) {
            float4 p = mix(float4(c.bg, -1.0, 2.0 / 3.0), float4(c.gb, 0.0, -1.0 / 3.0), step(c.b, c.g));
            float4 q = mix(float4(p.xyw, c.r), float4(c.r, p.yzx), step(p.x, c.r));
            float d = q.x - min(q.w, q.y), e = 1e-10;
            return float3(abs(q.z + (q.w - q.y) / (6.0 * d + e)) * 360.0, d / (q.x + e), q.x);
        }

        static float3 rollRGB(float3 c) {
            float3 p = abs(fract(c.x / 360.0 + float3(1.0, 2.0 / 3.0, 1.0 / 3.0)) * 6.0 - 3.0);
            return c.z * mix(float3(1.0), saturate(p - 1.0), c.y);
        }

        // How much of each of the eight colours a hue is; together 1.
        static void rollShares(float hue, thread float4 &a, thread float4 &b) {
            float4 da = abs(hue - \(degrees(MixerHue.allCases[0..<4]))), db = abs(hue - \(degrees(MixerHue.allCases[4..<8])));
            da = min(da, 360.0 - da);
            db = min(db, 360.0 - db);
            a = exp(-da * da / 480.0);
            b = exp(-db * db / 480.0);
            float sum = max(dot(a, float4(1.0)) + dot(b, float4(1.0)), 1e-5);
            a /= sum;
            b /= sum;
        }


        """

    private static let mixerSource = numbers + bands + """
        [[stitchable]] float4 rollMixer(
            coreimage::sample_t s, float4 hueA, float4 hueB, float4 saturationA, float4 saturationB, float4 lightA, float4 lightB
        ) {
            float3 code = rollCode(s.rgb), inside = max(code, 0.0);
            float3 c = rollHSV(inside);
            float4 a, b;
            rollShares(c.x, a, b);
            // Grey has no hue: it stays.
            float colourful = smoothstep(0.04, 0.2, c.y);
            float purer = max(1.0 + (dot(a, saturationA) + dot(b, saturationB)) * colourful, 0.0);
            c.x += (dot(a, hueA) + dot(b, hueB)) * colourful * 43.2;
            c.y = min(c.y * purer, 1.0);
            // Up to white, but light above white stays there.
            c.z = min(c.z * (1.0 + (dot(a, lightA) + dot(b, lightB)) * colourful * 0.65), max(c.z, 1.0));
            // What a strong colour has below 0 goes with its saturation.
            return float4(rollLight(rollRGB(c) + (code - inside) * purer), s.a);
        }
        """

    // MARK: Look

    private static let lookSource = numbers + bands + """
        // Dehaze, clarity, black and white. `around` and the result are in sRGB numbers: `rollToning` ends the look.
        [[stitchable]] float4 rollLook(
            coreimage::sample_t s, coreimage::sample_t around, float dehaze, float clarity, float grey, float4 greyA, float4 greyB
        ) {
            float3 c = rollCode(s.rgb), lowest = min(c, 0.0);
            float detail = dot(c - around.rgb, rollLuminance);
            if (dehaze != 0.0) {
                c = dehaze > 0.0 ? (c - 0.16 * dehaze) / (1.0 - 0.16 * dehaze) : mix(c, max(c, 0.74), -0.4 * dehaze);
                c = mix(float3(dot(c, rollLuminance)), c, 1.0 + 0.22 * dehaze);
            }
            c += detail * clarity * 0.9;
            // Black is the end, but a strong colour keeps what it had below 0.
            c = max(c, lowest);
            if (grey > 0.0) {
                float3 inside = rollHSV(max(c, 0.0));
                float4 a, b;
                rollShares(inside.x, a, b);
                float part = (dot(a, greyA) + dot(b, greyB)) * smoothstep(0.04, 0.3, inside.y);
                c = mix(c, float3(max(dot(c, rollLuminance), 0.0) * (1.0 + 0.9 * part)), grey);
            }
            return float4(c, s.a);
        }
        """

    private static let toningSource = numbers + """
        [[stitchable]] float4 rollToning(
            coreimage::sample_t s, float3 shadows, float3 midtones, float3 highlights, float3 all, float balance
        ) {
            float3 c = s.rgb;
            float tone = saturate(dot(c, rollLuminance) + balance * 0.25), middle = (tone - 0.5) / 0.24;
            c += shadows * (1.0 - smoothstep(0.05, 0.65, tone)) + midtones * exp(-middle * middle)
                + highlights * smoothstep(0.35, 0.95, tone) + all;
            return float4(rollLight(c), s.a);
        }
        """

    private static let vignetteSource = numbers + """
        // `amount` -1 to 1. From the middle of the picture to its corners, in the shape of the picture.
        [[stitchable]] float4 rollVignette(
            coreimage::sample_t s, float2 centre, float2 halfSize, float amount, coreimage::destination dest
        ) {
            float edge = smoothstep(0.3, 1.0, length((dest.coord() - centre) / halfSize) / M_SQRT2_F) * abs(amount);
            float3 c = rollCode(s.rgb);
            c = amount < 0.0 ? c * (1.0 - 0.85 * edge) : mix(c, max(c, s.a), 0.75 * edge);
            return float4(rollLight(c), s.a);
        }
        """

    private static let grainSource = """
        static float rollRandom(uint2 cell, uint seed) {
            uint h = cell.x * 0x8da6b343u + cell.y * 0xd8163841u + seed * 0xcb1ab31fu;
            h = (h ^ (h >> 16)) * 0x45d9f3bu;
            h = (h ^ (h >> 16)) * 0x45d9f3bu;
            h ^= h >> 16;
            return float(h >> 8) / 16777216.0;
        }

        // One number for each grain, around 0. The same ones in every render.
        [[stitchable]] float4 rollGrain(float seed, coreimage::destination dest) {
            uint2 cell = uint2(int2(floor(dest.coord())) + 4096);
            float sum = rollRandom(cell, uint(seed)) + rollRandom(cell, uint(seed) + 1) + rollRandom(cell, uint(seed) + 2);
            return float4(sum - 1.5, 0.0, 0.0, 1.0);
        }
        """

    private static let grainOnSource = numbers + """
        [[stitchable]] float4 rollGrainOn(coreimage::sample_t s, coreimage::sample_t grain, float amount) {
            float3 c = rollCode(s.rgb);
            // Film shows it most in the middle tones.
            float tone = saturate(dot(c, rollLuminance)), middle = 1.0 - (2.0 * tone - 1.0) * (2.0 * tone - 1.0);
            return float4(rollLight(c + grain.r * amount * (0.25 + 0.75 * middle) * s.a), s.a);
        }
        """

    // MARK: Masks

    private static let join = """
        static float4 rollJoin(float before, float part, float adds) {
            float now = adds > 0.5 ? max(before, part) : before * (1.0 - part);
            return float4(float3(now), 1.0);
        }


        """

    private static let areaPictureSource = """
        // Several pictures and strokes in one (see `MaskAreas`): what they leave of the area before them, and what they add.
        [[stitchable]] float4 rollAreaPicture(coreimage::sample_t s, coreimage::sample_t kept, coreimage::sample_t added) {
            return float4(float3(max(s.r * saturate(kept.r), saturate(added.r))), 1.0);
        }
        """

    private static let areaLinearSource = join + """
        [[stitchable]] float4 rollAreaLinear(
            coreimage::sample_t s, float2 from, float2 way, float adds, coreimage::destination dest
        ) {
            // `way` is short for a line without a length; then it has no side that is full.
            float along = dot(dest.coord() - from, way) / max(dot(way, way), 1e-6);
            return rollJoin(s.r, dot(way, way) > 1e-6 ? 1.0 - smoothstep(0.0, 1.0, along) : 0.0, adds);
        }
        """

    private static let areaRadialSource = join + """
        // `turn`: cosine and sine of its angle. `start`: where it begins to fade, 1 is its edge.
        [[stitchable]] float4 rollAreaRadial(
            coreimage::sample_t s, float2 centre, float2 radius, float2 turn, float start, float adds, coreimage::destination dest
        ) {
            float2 d = dest.coord() - centre;
            // y is up here, and the angle is clockwise.
            float2 own = float2(d.x * turn.x - d.y * turn.y, d.x * turn.y + d.y * turn.x) / radius;
            return rollJoin(s.r, 1.0 - smoothstep(start, 1.0, length(own)), adds);
        }
        """

    private static let withinSource = """
        [[stitchable]] float4 rollWithin(coreimage::sample_t before, coreimage::sample_t after, coreimage::sample_t area) {
            return area.r <= 0.0 ? before : mix(before, after, area.r);
        }
        """
}

extension CIColorKernel {
    /// Kernels from their Metal functions, by name. One that does not compile is missing, and the log says why.
    ///
    /// Each one is compiled alone, in a library of its own. Core Image finds a compiled program again by its library and the
    /// shape of the filter graph, not by the function: of two kernels from one library, the second one in a context can
    /// give a black picture, or the picture of the first one (seen on macOS 26.1).
    ///
    /// The system keeps what it compiled, also for the next launch. The first time takes about half a second for each.
    static func compiled(_ sources: [String: String]) -> [String: CIColorKernel] {
        let all = Array(sources), result = Mutex<[String: CIColorKernel]>([:])
        DispatchQueue.concurrentPerform(iterations: all.count) { index in
            let (name, source) = all[index], log = Logger(subsystem: "app.roll", category: "render")
            do {
                let kernels = try CIKernel.kernels(withMetalString: "#include <CoreImage/CoreImage.h>\nusing namespace metal;\n" + source)
                guard let kernel = kernels.first(where: { $0.name == name }) as? CIColorKernel else {
                    return log.fault("The kernel \(name) is missing")
                }
                result.withLock { $0[name] = kernel }
            } catch {
                log.fault("The kernel \(name) does not compile: \(error)")
            }
        }
        return result.withLock { $0 }
    }
}
