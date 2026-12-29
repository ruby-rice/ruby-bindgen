# Type Mapping

## String and Pointer Types

C uses `char *` for both strings and raw memory buffers. `ruby-bindgen` uses const-qualification and context to pick an FFI type as shown in the following table:

| Context | `const char *` | `char *` |
|---------|---------------|----------|
| Function parameters | `:string` | `:pointer` |
| Function returns | `:string` | `:pointer` |
| Callback returns | `:pointer` | `:pointer` |
| Struct/union fields | `:string` | `:pointer` |

Since `const char *` is a read-only string, FFI can safely auto-convert it to a Ruby `String`. On the other hand, `char *` often indicates a caller-allocated buffer (e.g., `char *buf, size_t buf_size`), so it is safer to map it to `:pointer`. This allows callers to create the buffer with `FFI::MemoryPointer.new`. Callback returns always use `:pointer` regardless of const because FFI cannot manage the lifetime of callback-returned strings.

If a specific function needs a different type mapping, use [`symbols: overrides:`](../configuration.md#overrides-ffi-only) to replace the generated signature.

## Struct Pointer Types

When a function parameter is a pointer to a struct, `ruby-bindgen` generates `StructName.by_ref`. This is correct for the common case of passing a single struct by pointer:

```c
int proj_get_area_of_use(PJ *obj, double *west, ...);
// → attach_function :proj_get_area_of_use, ..., [:pointer, :pointer, ...], :int
```

However, `.by_ref` is **wrong** when the pointer is actually an array of structs. `ruby-bindgen` cannot distinguish these cases from the C signatures — both are `SomeStruct *`.

Below are two common patterns to help decide.

### Array parameters
Look for a count parameter that either precedes or follows the struct pointer:

```c
PJ *proj_create_conversion(PJ_CONTEXT *ctx, ..., int param_count,
                            const PJ_PARAM_DESCRIPTION *params);
```

Here `params` points to an array of `param_count` structs. The caller allocates the array with `FFI::MemoryPointer` and writes structs into it.

### Array returns
A function returns a pointer to a statically-allocated or heap-allocated array of structs:

```c
const PJ_OPERATIONS *proj_list_operations(void);
```

This returns a NULL-terminated array of `PJ_OPERATIONS` structs, not a single struct. The caller iterates the array by advancing the pointer.

Use [`symbols: overrides:`](../configuration.md#overrides-ffi-only) to fix these:

```yaml
symbols:
  overrides:
    proj_create_conversion: "[:pointer, :string, :string, :string, :string, :string, :string, :int, :pointer], :pointer"
    proj_list_operations: "[], :pointer"
```

## Union Pointer Types

The same considerations apply to unions. When a function takes a pointer to a union, `ruby-bindgen` generates `UnionName.by_ref`. As with structs, this is wrong when the pointer is actually an array of unions — use [`symbols: overrides:`](../configuration.md#overrides-ffi-only) to fix these cases.


## Struct Layout

`FFI::Struct` places fields using natural alignment. `ruby-bindgen` compares that with the layout libclang reports and, if they differ, adds what is needed to match:

| C construct | Generated Ruby |
|-------------|----------------|
| `#pragma pack`, `__attribute__((packed))`, over-aligned structs | `packed N` |
| Bitfields | An integer field holding the bits, plus a reader and writer method for each bitfield |
| Anonymous struct and union members | Fields of the containing struct, as in C |

### Bitfields

Bitfields are methods, not layout fields:

```c
struct Flags {
  unsigned int mode : 3;
  unsigned int level : 5;
  int count;
};
```

```ruby
flags = Flags.new
flags.mode = 2      # bitfield
flags[:count] = 10  # normal field
```

A bitfield whose name is already a method on `FFI::Struct`, such as `size`, gets a trailing underscore: `flags.size_`. Enum bitfields return integers. If no integer can hold a bitfield, which can happen in packed structs, `ruby-bindgen` prints a warning and leaves out its methods. The rest of the struct is still laid out correctly.

### Passing structs by value

FFI uses the generated layout to read and write a struct and to pass a pointer to it. Passing or returning a struct by value also involves [libffi](https://github.com/libffi/libffi), which decides which registers to use. libffi assumes that fields are naturally aligned, so passing a packed struct by value can give the C function the wrong data. On Linux this happens with a packed `struct { char a; double b; }`, for example. Pointers to packed structs work.

If a library has a function like that, write a small C function that takes a pointer instead and call that one from Ruby.

### Platform differences

Some layouts depend on the platform. MSVC places certain bitfields differently from GCC and Clang, and `long` has 32 bits on Windows but 64 bits on Linux and macOS. When that changes a struct's explicit offsets, both layouts are generated:

```ruby
class Options < FFI::Struct
  if FFI::Platform.windows?
    packed 8
    layout :size, :uint, 0,
           :_bitfields_0, :uint8, 8,
           :path, :string, 16
  else
    packed 8
    layout :size, :uint, 0,
           :_bitfields_0, :uint8, 6,
           :path, :string, 8
  end
end
```

You can generate the bindings on any of these platforms and use them on all of them. You do not need the other platform's compiler or headers. See [Struct Layouts](../architecture.md#struct-layouts) for how `ruby-bindgen` works out the other layout.

If it cannot do so, it prints a [warning](../troubleshooting.md#warning-could-not-determine-the-layout-of) and generates only the layout for the current platform.

This has some limits:

- Both layouts use the pointer size of the platform the bindings are generated on, so 32-bit platforms need their own bindings.
- If the header itself declares different fields per platform, for example with `#ifdef _WIN32`, only the fields for the current platform are generated.
- Packing that has no effect on the current platform is not noticed. For example, `#pragma pack(4)` changes nothing on Windows for a struct with a `char` and a `long`, but it does on Linux, where `long` has 64 bits. Generate the bindings on Linux or macOS if a header packs structs that contain `long`.
- The bitfield methods assume a little-endian machine.
