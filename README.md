# FG-Metal

**Frame generation for games and renderers on Apple silicon.** FG-Metal takes two Metal textures and generates an intermediate frame on the GPU. It works directly with a renderer’s output, without recording the desktop.

Use the **Metal preview** to see a generated frame, or integrate the **C++23 SDK** into a renderer. Game integration currently requires an adapter. There’s no universal game installer.

## Try the preview

For the MetalFX path, use macOS 26 or later on a Mac that supports MetalFX frame interpolation. Install Xcode with the macOS 26 SDK, CMake 3.25 or newer, and Ninja. From the repository root, run

```sh
cmake -S . -B build/preview -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build/preview --target framegen-test-metal
FRAMEGEN_METAL_BACKEND=FFX_METALFX build/preview/adapters/test-metal/framegen-test-metal.app/Contents/MacOS/framegen-test-metal
```

The preview generates a midpoint from two synthetic images. It runs independently of any game and needs no downloaded model. Run the executable directly as shown so it receives the backend setting.

## Choose a backend

| Backend | Best fit | Setup |
| --- | --- | --- |
| `FFX_METALFX` | Real-time interpolation with FidelityFX optical flow, scene detection and Apple MetalFX | Set `FRAMEGEN_METAL_BACKEND=FFX_METALFX` before starting the host. |
| `RIFE` | Neural interpolation with Practical-RIFE v4.26 | The SDK default. [Convert the weights](tools/rife/README.md) and set `FRAMEGEN_MODEL_WEIGHTS` to the resulting `.fgweights` file. |

## Integrate with a renderer

1. Link `framegen::metal` and create a [Metal device adapter](include/framegen/metal.hpp). Wrap your existing textures or allocate them through the adapter.
2. Submit consecutive frames with increasing timestamps in the same clock domain to [FrameGenerator](include/framegen/frame_generator.hpp). Use `interpolation = 0.5` for a midpoint.
3. Wait for the GPU completion event before sampling the output. Present frames in order and keep the original source available if generation misses its slot.

The [preview source](adapters/test-metal/main.mm) demonstrates texture creation, submission and GPU synchronization. For C hosts, see the [C API](include/framegen/api.h) and [Metal bindings](include/framegen/metal_api.h).

## Game integration

The current Highball / D3DMetal candidate targets **offline Elden Ring**. Testing so far has focused on an M3 MacBook Air with a 60 Hz display. The latest build uses MetalFX with adaptive frame pacing, motion recovery and HUD protection. On eligible devices it updates the HUD directly in the generated texture, saving a full-frame copy.

Earlier gameplay tests exposed stutters, input delay and intermittent generation. The latest changes have been tested with synthetic workloads and still need gameplay validation. Generated frames can improve visual smoothness without increasing the game’s input sampling rate.

[Supervised test guide](experiments/metalfx_frame_interpolator_R93/r217-live/README.md) · [HUD preservation](docs/HUD_PRESERVATION.md) · [Temporal quality](docs/TEMPORAL_QUALITY.md)

## Build and test

```sh
cmake --build build/preview
ctest --test-dir build/preview --output-on-failure
```

For the portable C++ core, configure with `-DFRAMEGEN_BUILD_METAL=OFF -DFRAMEGEN_BUILD_TEST_METAL=OFF`. On a supported Mac, add `-DFRAMEGEN_BUILD_R217=ON` to include the live integration tests. They run without launching a game or modifying Highball.

[Architecture](ARCHITECTURE.md) · [Verification](docs/VERIFICATION.md) · [Contributing](CONTRIBUTING.md) · [Credits and provenance](PROVENANCE.md) · [Apache 2.0](LICENSE)
