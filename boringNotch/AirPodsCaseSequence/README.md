# AirPodsCaseSequence

Pre-rendered 3D turn used by the AirPods **connect** notice. The app never runs 3D at runtime: it
loads these PNGs once and steps through them a single time (~1 s), then holds the last frame until
the notice is retracted. It never loops.

## Files expected here

```
frame_00.png … frame_23.png
```

- 24 frames, `192×192`, PNG **with alpha** (RGBA).
- Subject: white AirPods in an **open** charging case.
- Motion: starts from a slightly side-on angle and turns to the front, easing to a gentle stop.
- Camera, lighting and frame centre are **fixed** across all 24 frames; only the subject rotates.
- The open lid must never be cropped by the frame edge.
- Frame 23 is the settled front view and is also what is shown as a static image.

If any of the 24 files is missing, `AirPodsCaseSequence.frames` stays empty and the notice falls
back to the system SF Symbol — no stand-in artwork is ever substituted.

## Status

**No frames are bundled yet.** The source model requires a signed-in Sketchfab session to download
(see attribution below), and no offline renderer was available on the build machine, so nothing was
fabricated to fill the gap.

## Attribution

Source model: **Airpods Pro With Magsafe Charging Case Ios15**
Author: **polyman Studio (@Polyman_3D)**
Link: https://sketchfab.com/3d-models/airpods-pro-with-magsafe-charging-case-ios15-52e5f28b37f94f05b6c0768773137689
License: **Creative Commons Attribution 4.0 (CC BY 4.0)** — https://creativecommons.org/licenses/by/4.0/
License requirements: author must be credited; commercial use is allowed.

Modifications made to the original model when the frames are produced:

- re-rendered offline into a 24-frame 192×192 RGBA PNG sequence;
- camera, lighting and frame centre fixed; only the subject rotates from a slightly side-on angle
  to the front, easing to a stop;
- the case is shown open with the AirPods seated;
- no geometry, texture or trademarked artwork from iOS or any Apple system asset is used.
