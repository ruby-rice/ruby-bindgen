# Architecture

`ruby-bindgen` uses [libclang](https://clang.llvm.org/doxygen/group__CINDEX.html), via [ffi-clang](https://github.com/ioquatix/ffi-clang), to parse C and C++ header files.

Libclang represents the [Abstract Syntax Tree (AST)](https://en.wikipedia.org/wiki/Abstract_syntax_tree) as a hierarchy of cursors. Each cursor is a node representing a declaration, statement, or expression. For example, parsing this header:

```cpp
namespace cv {
  class Mat {
    Mat(int rows, int cols, int type);
    int rows;
    bool empty() const;
  };
}
```

Produces a cursor tree like:

```
namespace (cv)
  └── class_decl (Mat)
        ├── constructor (Mat)
        │     ├── parm_decl (rows)
        │     ├── parm_decl (cols)
        │     └── parm_decl (type)
        ├── field_decl (rows)
        └── cxx_method (empty)
```

For C and C++ bindings, `ruby-bindgen` uses a [visitor pattern](https://en.wikipedia.org/wiki/Visitor_pattern)-style traversal to walk this tree. Each cursor kind is dispatched to a corresponding `visit_*` method (e.g., `visit_class_decl`, `visit_cxx_method`), which generates binding code via ERB templates.

``` mermaid
flowchart TD
    subgraph Input
        H["C/C++ headers"]
        Y["bindings.yaml"]
    end

    subgraph Parsing
        FC["ffi-clang"]
        AST["AST"]
        FC --> AST
    end

    subgraph "Code Generation"
        V1["Generator"]
        ERB1["ERB templates"]
        V1 --> ERB1
    end

    subgraph Output
        F["Rice/FFI files"]
    end

    H --> FC
    Y --> V1
    AST --> V1
    ERB1 --> F
```

For CMake bindings, `ruby-bindgen` runs as a second pass, scanning the output directory for previously generated `*-rb.cpp` files.

``` mermaid
flowchart TD
    subgraph Input
        Y["cmake-bindings.yaml"]
        S["*-rb.cpp"]
    end

    subgraph "Code Generation"
        V2["CMake generator"]
        ERB2["ERB templates"]
        V2 --> ERB2
    end

    subgraph Output
        F["CMakeLists.txt / CMakePresets.json"]
    end

    Y --> V2
    S --> V2
    ERB2 --> F
```

## Source Layout

The [key classes](#key-classes) live under `lib/ruby-bindgen/`. Each output format (Rice, FFI, CMake) has its own directory under `generators/` containing both the generator implementation and its ERB templates.

```
lib/ruby-bindgen/
├── config.rb                    # YAML config loading
├── inputter.rb                  # Header file discovery
├── outputter.rb                 # File writing with cleanup
├── parser.rb                    # ffi-clang AST parsing
├── name_mapper.rb               # Exact/regex name remapping
├── namer.rb                     # C++ → Ruby name conversion
├── symbols.rb                   # skip / version / override matching
├── symbol_entry.rb              # Per-symbol skip/version/override record
├── symbol_candidates.rb         # Candidate name generation for lookup
├── type_pointer_formatter.rb    # Pointer type formatting helpers
├── version.rb
├── refinements/                 # Extensions to ffi, ffi-clang and stdlib classes
│   ├── ffi_array_variables.rb   # FFI::Library: array variables, copied into generated bindings
│   ├── ffi_bitfields.rb         # FFI::Struct: bitfields, copied into generated bindings
│   ├── cursor.rb                # Cursor: ruby_name, cruby_name, anonymous_definer, namer
│   └── string.rb                # String: camelize, underscore, upcase_first
└── generators/
    ├── generator.rb             # Base class shared by generators
    ├── rice/                    # C++ Rice binding generator
    │   ├── rice.rb              # Main C++ generator (AST visitor); the helpers
    │   │                        # below are nested under Rice (e.g.
    │   │                        # RubyBindgen::Generators::Rice::TypeSpeller).
    │   ├── type_speller.rb      # Reconstructs qualified C++ type names
    │   ├── type_index.rb        # Index of typedefs and template instantiations
    │   ├── signature_builder.rb # Builds Rice method signatures
    │   ├── template_resolver.rb # Class template resolution
    │   ├── iterator_collector.rb# Detects begin/end iterator pairs
    │   ├── function_pointer.rb  # Function pointer typedef handling
    │   ├── reference_qualifier.rb# Reference / const qualifiers
    │   └── *.erb                # ERB templates
    ├── ffi/                     # C FFI binding generator
    │   ├── ffi.rb               # Main C generator
    │   ├── record_layout.rb     # Describes a struct's layout to FFI::Struct
    │   ├── layout_probe.rb      # Finds a struct's layout on the other platform
    │   └── *.erb                # ERB templates
    └── cmake/                   # CMake build file generator
        ├── cmake.rb             # Main CMake generator
        ├── guard.rb             # Per-target build guards
        └── *.erb                # ERB templates
```

Most generator methods delegate to ERB templates for code generation. Each template receives the current cursor and any generator state as local variables, and outputs a string of generated code.

For example, the Rice generator's `cxx_method.erb` template generates a `define_method` call:

```cpp
define_method<%= signature %>("<%= name %>", &<%= qualified_parent %>::<%= cursor.spelling %>,
  <%= all_args.join(", ") %>)
```

## Key Classes

### Config

The `Config` class loads the YAML configuration file and resolves platform-specific settings. It detects whether to use `clang:` or `clang-cl:` based on `RUBY_PLATFORM` (`mswin` uses `clang-cl:`; Linux, macOS, and MinGW use `clang:`), resolves relative paths against the config file's directory, and provides hash-like access to all configuration values.

### Inputter

The `Inputter` class discovers header files to process. Given a base directory and glob patterns from the config (`match:` and `skip:`), it iterates over matching files and yields both absolute and relative paths.

### Parser

The `Parser` class wraps ffi-clang's `Index` and drives the processing loop:

```ruby
def generate(visitor)
  visitor.visit_start

  inputter.each do |path, relative_path|
    translation_unit = @index.parse_translation_unit(path, clang_args, [],
      [:detailed_preprocessing_record, :skip_function_bodies])
    visitor.visit_translation_unit(translation_unit, path, relative_path)
  end

  visitor.visit_end
end
```

For each header file, it calls `parse_translation_unit`, which returns a translation unit object. Visitors access the root cursor via `translation_unit.cursor`.

Parse options include `:skip_function_bodies` (we only need declarations, not implementations) and `:detailed_preprocessing_record` (to see preprocessor directives).
The parser also checks diagnostics after each translation unit and raises on fatal/error diagnostics.

### Outputter

The `Outputter` class writes generated files to the output directory. It tracks all written paths and applies whitespace cleanup (removing excessive blank lines and blank lines before closing braces) to keep the output tidy.

### Namer

The `Namer` class converts C++ names to Ruby conventions:

- `CamelCase` class names stay as-is (Ruby classes are CamelCase)
- `camelCase` and `PascalCase` method names become `snake_case`
- `isFoo()` / `is_foo()` become `foo?` (any `bool`-returning method whose name starts with `is`, plus any zero-arg `bool`-returning method, gets the `?` suffix)
- C++ operators map to Ruby operators (`operator+` → `+`, `operator==` → `==`)
- `operator[]` maps to both `[]` and `[]=` (if the return type is a reference)
- `operator()` maps to `call`
- Conversion operators like `operator int()` map to `to_i`, `operator string()` to `to_s`
- C variable names for Rice classes use the `rb_c` prefix (e.g., `rb_cCvMat`)

## Extensions to ffi-clang and stdlib

The `lib/ruby-bindgen/refinements/` directory holds open monkey-patches that
extend ffi, ffi-clang and Ruby's `String`. They are loaded globally — not actual
Ruby refinements — so any code that loads `ruby-bindgen` sees the additions.

- **Cursor** (`refinements/cursor.rb`) — adds `ruby_name`, `cruby_name`,
  `anonymous_definer`, and a class-level `namer` accessor that the generators
  set during `generate`.
- **FFI::Library** (`refinements/ffi_array_variables.rb`) — lets
  `attach_variable` attach arrays. See [Array Variables](c/types.md#array-variables).
- **FFI::Struct** (`refinements/ffi_bitfields.rb`) — adds bitfields. See
  [Bitfields](#bitfields).
- **String** (`refinements/string.rb`) — adds `camelize`, `underscore`, and
  `upcase_first` for name conversion.

Reconstructing qualified C++ type names is handled by the `TypeSpeller` class
(`lib/ruby-bindgen/generators/rice/type_speller.rb`), which calls
`FFI::Clang::Type#fully_qualified_name` (provided directly by ffi-clang ≥
0.16) and post-processes the result. See [Type Spelling](type_spelling.md).

## Rice Generator Details

The Rice generator is the largest part of the codebase because C++ has the most features to handle. Some notable aspects:

### Traversal

The generator traverses the AST recursively. Each cursor kind is dispatched to a `visit_*` method (e.g., `visit_class_decl`, `visit_cxx_method`) which checks whether the cursor should be skipped and, if not, renders an ERB template to generate the binding code.

### Filtering

Before generating code for a cursor, the visitor applies several filters. See [filtering](cpp/filtering.md) for details.

### Template Handling

C++ class templates require special treatment. See [templates](cpp/templates.md) for details.

### Type Spelling

Reconstructing correct C++ type names from libclang's type information is one of the trickiest parts of the codebase. The `TypeSpeller` class (`lib/ruby-bindgen/generators/rice/type_speller.rb`) handles:

- Namespace qualification (`cv::Mat` not `Mat`)
- Template argument qualification (`std::vector<cv::Point>` not `std::vector<Point>`)
- Typedef resolution (knowing when to use the alias vs the underlying type)
- Dependent types in templates (adding `typename` where required)
- Elaborated types (`enum Foo` vs `Foo`)

### Default Arguments

Libclang provides limited information about default argument values. `ruby-bindgen` extracts default values from the source text and wraps them in `static_cast` with fully qualified types to ensure they compile in the generated context:

```cpp
// Original: void resize(int size, const Scalar& value = Scalar())
// Generated:
Arg("value") = static_cast<const cv::Scalar&>(cv::Scalar())
```

## FFI Generator Details

### Struct Layouts

A wrong struct layout does not cause an error. Reads and writes just hit the wrong memory. So the FFI generator never assumes that `FFI::Struct` will place fields where the C compiler does. See [Type Mapping](c/types.md#struct-layout) for what the generated code looks like.

``` mermaid
flowchart TD
    A["Struct in the header"] --> B{"Does FFI's natural<br/>alignment match libclang?"}
    B -->|Yes| C["Plain layout"]
    B -->|No| D["Write a temporary header<br/>with just this struct"]
    D --> E{"Same layout as the real<br/>struct on this platform?"}
    E -->|No| F["Warn, use this<br/>platform's layout only"]
    E -->|Yes| G["Parse it for the<br/>other platform"]
    G --> H{"Do the two<br/>layouts differ?"}
    H -->|No| I["One layout"]
    H -->|Yes| J["if FFI::Platform.windows?"]
```

`RecordLayout` (`lib/ruby-bindgen/generators/ffi/record_layout.rb`) compares the offsets, size and alignment that libclang reports with what `FFI::Struct` would do by itself. It adds as little as possible: nothing if FFI is already right, `packed` if the fields only need a smaller alignment, and otherwise an offset for every field. 
### Bitfields

FFI has no bitfields, so `lib/ruby-bindgen/refinements/ffi_bitfields.rb` adds them. It extends FFI's own `StructLayoutBuilder`, `StructLayout` and `Struct`, and uses nothing from `ruby-bindgen`, so that it can be moved into FFI one day. It does nothing if FFI already supports bitfields.

It is used in two places:

- `RecordLayout` uses its placement rules to predict what `FFI::Struct` will do.
- If a header has bitfields, the generator copies it next to the bindings, which then need no gem other than `ffi`.

`BitfieldAllocator` holds the rules. GCC and Clang use the next free bit, unless the field would cross a boundary of its type. MSVC allocates a whole integer and fills it with the bitfields that follow, for as long as they fit and their types have the same size. GCC on Windows uses the rules of MSVC for structs but not for unions. `test/ffi_bitfields_test.rb` compares the rules with Clang's for a large number of random structs, except for unions on MinGW, where Clang differs from GCC.

### Temporary Headers

Structs that need explicit offsets may be laid out differently on Windows than on Linux and macOS. Clang knows the layout rules of every platform it supports, and its `--target` option selects one. Parsing the original header that way does not work, though. It usually includes system headers, and those only support the platform they came from.

Instead, `LayoutProbe` (`lib/ruby-bindgen/generators/ffi/layout_probe.rb`) writes a temporary header that contains only the struct and any structs nested in it, using built-in C types and no `#include`s. For example, take this struct:

```c
struct Record {
  char tag;
  union {
    int number;
    enum Letter letter;
  };
  const char *name;
  long count;
  unsigned flag : 1;
};
```

This is the temporary header:

```c
struct record_0 {
  char f0;
  union {
    int f1;
    unsigned int f2;
  };
  void *f3;
  long f4;
  unsigned int f5 : 1;
};
```

Types are simplified as long as that does not affect the layout:

- Pointers, including function pointers, become `void *`.
- Enums become their integer type.
- Typedefs are replaced by the type they stand for. Standard ones such as `int64_t` and `size_t` use clang's own macros, such as `__INT64_TYPE__`, because they stand for different types on each platform.

`LayoutProbe` then parses the temporary header twice:

1. **For the current platform.** The result must match the layout of the real struct. libclang does not report `#pragma pack` or alignment values, so `LayoutProbe` tries the possible ones until the layout matches. If none does, `ruby-bindgen` prints a warning and generates only the current platform's layout.
2. **For the other platform.** This is `<arch>-unknown-linux-gnu` when running on Windows and `<arch>-pc-windows-msvc` otherwise, where `<arch>` is the architecture of the current platform. Linux and macOS lay structs out the same way, so one target covers both.

Here `flag` is at byte 20 on Windows but at byte 24 on Linux and macOS, because `long` is larger there. So the generated class contains both layouts.

The temporary headers are deleted right after they are parsed. They are never written to the output directory, and the generated bindings do not use them.
