# CMake Output

The CMake format scans the output directory for `*-rb.cpp` files and generates:

``` mermaid
flowchart LR
    subgraph Input
        CF["cmake-bindings.yaml"]
        S1["*-rb.cpp"]
    end

    CF & S1 --> RB["ruby-bindgen"]

    subgraph "CMake Output"
        C1["CMakeLists.txt"]
        C2["CMakePresets.json"]
    end

    RB --> C1 & C2
```

## Project Files

When the `project` option is set, `ruby-bindgen` generates the root `CMakeLists.txt` and `CMakePresets.json`. When `project` is omitted, these files are **not** generated — only subdirectory `CMakeLists.txt` files are produced. This is useful when you want to create and manage the root project files yourself and only regenerate subdirectory files on subsequent runs.

## Top-level CMakeLists.txt

The top-level `CMakeLists.txt` is a complete project file that configures the entire build:

- C++17 by default. To use a newer standard, pass it to CMake, for example `cmake --preset linux-debug -DCMAKE_CXX_STANDARD=23`
- Rice fetched from GitHub via `FetchContent`
- Ruby detection via `find_package(Ruby)`
- Library target (SHARED on MSVC, MODULE elsewhere)
- Extension output configuration (correct suffix, visibility settings)
- Subdirectory includes and `*-rb.cpp` source file listing

For a well-documented example, see the [BitmapPlusPlus-ruby CMakeLists.txt](https://github.com/ruby-rice/BitmapPlusPlus-ruby/blob/main/ext/CMakeLists.txt). For details on how Rice uses CMake, see the Rice [CMake](https://ruby-rice.github.io/4.x/packaging/cmake/) documentation.

## CMakePresets.json

The top-level directory also gets a `CMakePresets.json` with build presets for all major platforms. For an example, see the [BitmapPlusPlus-ruby CMakePresets.json](https://github.com/ruby-rice/BitmapPlusPlus-ruby/blob/main/ext/CMakePresets.json). For details, see the Rice [CMakePresets.json](https://ruby-rice.github.io/4.x/packaging/cmake/#cmakepresetsjson) documentation.

| Preset | Platform | Compiler |
|--------|----------|----------|
| `linux-debug` / `linux-release` | Linux | GCC/Clang |
| `macos-debug` / `macos-release` | macOS | Clang |
| `msvc-debug` / `msvc-release` | Windows | MSVC |
| `mingw-debug` / `mingw-release` | Windows | MinGW GCC |
| `clang-windows-debug` / `clang-windows-release` | Windows | clang-cl |

All presets use [Ninja](https://ninja-build.org/) as the build generator and include appropriate compiler flags for each platform (visibility settings, debug info, optimization levels).

## Subdirectories

Each subdirectory containing `*-rb.cpp` files gets a minimal `CMakeLists.txt` that lists its source files and any nested subdirectories:

```
ext/generated/
  CMakeLists.txt          # root project (requires project option)
  CMakePresets.json       # build presets
  core/
    CMakeLists.txt        # add_subdirectory("hal") + target_sources(...)
    matrix-rb.cpp
    image-rb.cpp
    hal/
      CMakeLists.txt      # target_sources(...)
      interface-rb.cpp
```

```cmake
# Subdirectories
add_subdirectory("hal")

# Sources
target_sources(${CMAKE_PROJECT_NAME} PUBLIC
  "matrix-rb.cpp"
  "image-rb.cpp"
)
```

When `guards` are configured, the generator groups matching directories and files under raw CMake `if(...)` blocks in the generated `CMakeLists.txt`:

```yaml
guards:
  TARGET OpenCV::dnn:
    - opencv2/dnn
  OpenCV_HAS_CUDA:
    - opencv2/cuda*-rb.cpp
```

```cmake
# Subdirectories
add_subdirectory("core")

# Sources
target_sources(${CMAKE_PROJECT_NAME} PRIVATE
  "core-rb.cpp"
)

if(TARGET OpenCV::dnn)
  add_subdirectory("dnn")
endif()

if(OpenCV_HAS_CUDA)
  target_sources(${CMAKE_PROJECT_NAME} PRIVATE
    "cudaarithm-rb.cpp"
    "cudaimgproc-rb.cpp"
  )
endif()
```
