# Civic model for the app

Blender scripts that turn the free Sketchfab Civic into the two models the app
loads: `ios/CarLights/Civic.usdz` (the car) and `ios/CarLights/CivicReflection.usdz`
(the lighter copy used for the floor reflection).

## Credit

This work is based on "honda civic"
(https://sketchfab.com/3d-models/honda-civic-81317a396a1947d48fa17d1c1cb20108)
by ItsDiyor (https://sketchfab.com/ItsDiyor), licensed under CC-BY-4.0
(http://creativecommons.org/licenses/by/4.0/).

Changes: Si-style black spoiler, rear badge moved and reduced to CIVIC, other
badges and both licence plates removed, doors and trunk renamed for animation,
footwell light markers added, polygons reduced and parts the app camera never
sees removed.

## Rebuilding

Needs Blender 5 (`brew install --cask blender`).

1. Download the glTF version of the model from Sketchfab, import `scene.gltf`
   into Blender and save it next to these scripts as `civic_import.blend`.
2. `blender -b --python si.py`: exterior changes, saves `civic_si.blend`.
3. `blender -b --python export.py -- --ratio 0.2`: the car, `Civic.usdz`.
4. `blender -b --python export.py -- --ratio 0.1 --reflection`: the
   reflection, `CivicReflection.usdz`.
5. Copy both `.usdz` files into `ios/CarLights/`.

`export.py` options:

- `--ratio`: how much of each large part's polygons to keep.
- `--no-cull`: keep faces the camera can't see. Culling assumes the camera in
  `CarView.swift`: re-run the export if you move it a lot.
- `--reflection`: the reflection model (smaller textures, written to
  `CivicReflection.usdz`).
