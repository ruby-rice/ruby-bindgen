## Unreleased

### Changes

* Drop support for Ruby 3.2 and add support for Ruby 4.1
* When a declaration is not supported, say which one it is, where it is and how to skip it

### Bug Fixes

* Generate functions and methods whose names only start with `operator`, such as `operatorCount()`
* Report every unsupported declaration. Some errors were lost, and the rest of the header was then left out of the bindings without a message
* CMake: Let `CMAKE_CXX_STANDARD` be set by the user instead of always using C++17
* CMake: Pass `/Zc:__cplusplus` and `/Zc:preprocessor` to MSVC, so that Ruby and Rice headers see the C++ standard in use
* Rice: Leave inline namespaces out of template arguments, for example `std::size_t` instead of `std::__1::size_t` with LLVM 23 on macOS
* FFI: Generate correct layouts for packed and over-aligned structs, bitfields and anonymous members.
* FFI: Support bitfields. They are read and written like any other field, `struct[:field]`
* FFI: Generate both layouts when a struct is laid out differently on Windows than on Linux and macOS, so that the same bindings work on all of them
* FFI: Fix struct fields that are multi-dimensional arrays or arrays of struct pointers
* FFI: Support flexible array members, such as `int data[]` at the end of a struct. `char data[]` was read as a pointer, which could crash Ruby
* FFI: Fix global variables that are arrays, such as `extern const char name[]`. They were read as pointers, which could crash Ruby
* FFI: Use `:pointer` for pointers to structs that are defined later in the header. Previously the generated file raised a `NameError` when loaded

## 1.0.0 (2026-05-10)

First public release.

ruby-bindgen generates Rice C++ bindings, raw FFI bindings, and CMake build files
for Ruby extensions wrapping C and C++ libraries. It is driven by libclang and
configured via YAML.
