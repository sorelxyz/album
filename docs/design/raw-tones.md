# Better tone sliders and the RAW 9 decoder

Date: 2026-12-25.

## Why

The decoder (`CIRAWFilter`) cuts light at white, and `CIHighlightShadowAdjust` then works on what is left. Highlights
-100 gave flat grey areas and wrong colours, although the sensor had recorded the detail.

## Goals

- Highlights, Shadows, Whites, Blacks and Contrast work on the sensor's light, before the decoder's tone curve.
- The original, the editing copy, the thumbnail and the export show the same tones.
- A saved edit keeps its look until the user changes it to the new tone.
- "Enhanced" uses Apple's RAW 9 decoder where the system and the camera have it (macOS 27). One build runs on 26 and 27.

Not in this work: colour mixer, curve editor, masks, presets, Display P3 output, LibRaw.

## Approaches

1. **A filter in the decoder's linear step (`linearSpaceFilter`)**: chosen. Measured on versions 7 and 8: it runs after
   exposure and white balance and before the tone curve, and its light is not cut (1.96 at +2 EV). An editing copy has
   the same step between its white balance and its tone curve.
2. Extended range output and the old filters after it: less code, but the colours break (tested: strong orange).
3. An own tone curve instead of Apple's: full control, but every unedited photo would change its look.

## Design

- `LightTone` (RollIngest) has three small Metal kernels, compiled at run time. The gain of a pixel depends on the light
  of its area (a guided filter on a 512 px picture, so every size of a photo gets the same areas). It multiplies red,
  green and blue by one number, so colours stay. Apple's `CIGuidedFilter` was tried and gives no usable result.
- A JPEG or HEIC has nothing above white. There, Highlights darkens the tones just below white, and white stays light.
- `EditRecipe.version` 2 means the new tone. A version 1 recipe with a tone slider away from zero renders with the old
  filters. Without one, both versions give the same picture, so it becomes version 2 when it is read. The Light part
  offers "Use the new sliders" for an old edit, and the message has Undo.
- `EditRecipe.detail.enhanced` (off by default) asks for RAW 9. The renderer uses it when
  `supportedDecoderVersions` has version 9, else the standard decoder. The standard decoder stays below version 9 on every
  system, so an update of macOS changes no photo.
- An editing copy holds the picture of the standard decoder. "Enhanced" asks for the original, as the lens switch does.

## Left for macOS 27

RAW 9 cannot run on macOS 26, where this was built. To measure there: files of a supported camera, the speed of a slider, what
noise reduction and sharpness do below full size, and then whether "Enhanced" can be on by default.
