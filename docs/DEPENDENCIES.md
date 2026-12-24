# Dependency review · 2026-12-24 UTC

The native targets link platform libraries and project code. The main version
change affects three offline RIFE commands. Their [project](../tools/rife/pyproject.toml)
and [lock](../tools/rife/uv.lock) live together so normal C++ builds and
the standard-library Python analysis suite require no package install.

## Upgrade impact

| Area | Previous evidence → checked version | Impact and decision |
| --- | --- | --- |
| [PyTorch](https://github.com/pytorch/pytorch/releases/tag/v2.16.0) | 2.5.1 → 2.16.0 | High for conversion and CPU parity. The [2.5.1 loader advisory](https://github.com/pytorch/pytorch/security/advisories/GHSA-53q9-r3pm-6pq6) affects even restricted loading. Check size and digest before deserialization, keep `weights_only=True`, and refuse any change to the output digest. The model uses a state dictionary and eager inference, unaffected by TorchScript removal. |
| [NumPy](https://numpy.org/doc/stable/release/2.5.0-notes.html) | 2.1.3 → [2.5.5](https://github.com/numpy/numpy/releases/tag/v2.5.5) | Medium for dtype handling and reference metrics. Python 3.11 support ended in 2.5. Keep little-endian float32 weights and float64 accumulation. Apply the Gaussian as two [vector dot products](https://numpy.org/doc/stable/reference/generated/numpy.vecdot.html) over bounded stripes. |
| [Python](https://docs.python.org/3.15/whatsnew/3.15.html) and [uv](https://github.com/astral-sh/uv/releases/tag/0.14.0) | 3.11.16 → 3.15.3 and 0.12.19 → 0.14.0 | Medium for wheel availability. The isolated project targets CPython 3.12–3.15. Use explicit UTF-8 for generated JSON and keep the model environment separate from system Python. |
| [CMake](https://cmake.org/cmake/help/v4.5/release/4.5.html) | 4.4.3 bootstrap → 4.5.2 installed | Medium across all native targets. Adopt policies through 4.5, retain 3.25 compatibility and use `Threads::Threads` for the core worker. Headers suffice for the current C++23 tree, so module scanning stays off by default. |
| [Ninja](https://github.com/ninja-build/ninja/releases/tag/v1.13.2) and [Xcode](https://developer.apple.com/xcode/system-requirements) | Ninja 1.13.2 and Xcode 27.3 already installed | No package replacement required. The active SDK supplies Metal, MetalFX, MPSGraph and the other frameworks. Recheck both binary slices whenever the SDK changes. |

The reference runner compiles only the hashed source snapshots, including the
warp helper. It constructs the network on the [meta device and assigns the validated
CPU tensors](https://docs.pytorch.org/tutorials/recipes/recipes/module_load_state_dict_tips.html).
A path-backed memory map would reopen the checkpoint after verification.
A single bounded read keeps the hash and restricted loader on identical bytes.

[Practical-RIFE v4.26](https://github.com/hzwer/Practical-RIFE#trained-model)
remains the approved five-stage model. Replacing it would affect the schema,
MPSGraph implementation, weights and reference outputs. [AMD FSR SDK 2.4.0](https://github.com/GPUOpen-LibrariesAndSDKs/FidelityFX-SDK/releases/tag/v2.4.0)
is an upstream reference for a source port. Its Windows libraries and swapchain
changes have no binary upgrade path into this Metal project. Highball, Wine,
DXMT, DXVK and GPTK are external integration targets. See [provenance](../PROVENANCE.md).

## Build and platform checks

Use a new build directory after changing SDKs. An explicit
`CMAKE_OSX_SYSROOT` takes precedence over [SDKROOT](https://cmake.org/cmake/help/latest/variable/CMAKE_OSX_SYSROOT.html).
The default `macosx` name resolves against the selected developer tools.
Disabling Metal also disables its dependent host and injection targets.
CMake 3.25 needs an explicit AppleClang Objective-C++ dialect flag until
[frontend detection in 3.26](https://cmake.org/cmake/help/latest/variable/CMAKE_LANG_COMPILER_FRONTEND_VARIANT.html).
The DXMT and R217 provider tests use the C++ linker driver so CMake 3.25
emits the runtime search path for each adjacent dylib. Only macOS targets
enable the Metal adapters by default.

The portable core previously used compiler-specific 128-bit integers,
which blocked the Windows x86 build. It now splits the timestamp product
into 64-bit operations. Latency and guard calculations use integer ratios
to avoid rounding differences between arm64 and x86 above 2⁵³ ns. A local
comparison against the wide-integer interpolation formula matched in
6,350,000 cases. The property tests cover the boundaries and all three policies.

With CMake 4.5 and Ninja, strict diagnostics and the test preparation target
allow a focused build including the synthetic host, CLI and dylib.

```sh
cmake -S . -B build/check -G Ninja -Wstrict -Werror=author \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES="arm64;x86_64"
cmake --build build/check --target test_prep/all
ctest --test-dir build/check --no-tests=error --output-on-failure
python3 -m unittest discover -s tests -p 'test_*.py'
```

For older CMake versions use the [standard build](../README.md). The
[offline setup](../tools/rife/README.md) includes model verification. For
future upgrades, review direct pins, regenerate the scoped lock with
`uv lock --project tools/rife --upgrade`, and check the resulting tree.

```sh
uv tree --project tools/rife --locked --outdated
uv audit --project tools/rife --locked
uv sync --project tools/rife --locked --no-build --dry-run --python-platform x86_64-pc-windows-msvc
```

The [CPU index](https://docs.astral.sh/uv/guides/integration/pytorch/) is
explicitly scoped to torch on Linux and Windows. macOS uses the native
arm64 wheel. SymPy 1.14.0 requires mpmath below 1.4, so the lock retains
1.3.0 even though 1.4.1 is available.

## Local evidence

- macOS 27.3.1, Apple Silicon, Xcode 27.3. Universal Release passed 16/16
  with CMake 4.5.2 and 3.25.2. With `FRAMEGEN_BUILD_TOOLS=ON` and
  `FRAMEGEN_BUILD_R217=ON`, both passed 22/22 including the synthetic R217
  tests. The optional observer reports an SDK deprecation warning for
  `storeActionOptions`. The portable suite passed 9/9 with each version,
  including a 4.5.2 build using the 26.5 SDK. CMake 3.26.4 compiled the Metal
  library. The portable ThreadSanitizer build and a separate AddressSanitizer
  plus UndefinedBehaviorSanitizer build each passed 9/9.
- The core and nine test targets cross-compiled for Windows x86 and x64
  (MinGW-w64 GCC 16.2.0, POSIX threads) and iOS Simulator arm64. GCC
  reported partial aggregate initializer warnings. These were compile checks only.
- Rosetta executed 15 universal test binaries successfully. The injection test
  ran in the native suite only. The Metal C API test consumed regenerated
  weights on both architectures.
- The standard Python suite passed 69/69. The isolated RIFE suite passed 13/13
  on both CPython 3.12.16 and 3.15.3 with the same locked packages. See the [RIFE parity record](provenance/rife-v4.26.md)
  for the separate model checks. Comparing the same seeded 320×180 RGB pair
  reduced peak process memory from about 482 MiB to 39 MiB for SSIM. The two
  scores differed by less than 2e-16. The full comparator functions completed
  a 3840×2160 random pair at about 254 MiB peak. These are local process
  measurements with `/usr/bin/time -l`, unrelated to gameplay performance.
- Locked CPython 3.12–3.15 wheel installation plans resolved for macOS arm64
  (`MACOSX_DEPLOYMENT_TARGET=14.0`), Windows x64 and
  Linux glibc 2.28 x86_64 and aarch64. These were dry runs. Local uv audits
  for macOS, Windows x64 and both Linux architectures returned no known advisories.
- Linux and Windows execution, CI, packaged distribution, clean-machine
  installation and live Windows gameplay remain unverified.
