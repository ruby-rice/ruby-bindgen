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


## Array Variables

A global variable that is an array holds the elements themselves, not a pointer to them:

| C variable | Value in Ruby |
|------------|---------------|
| `extern const char name[16];` | An array of characters. Use `to_s` to get the text |
| `extern const int values[3];` | An array, with `[]` and `to_a` |
| `extern const int values[2][3];` | One array of 6 elements, row by row, because FFI cannot read an array of arrays. `values[1][2]` in C is `[1 * 3 + 2]` in Ruby |
| `extern const char name[];` | A pointer to the text. Use `read_string` to get it |
| `extern const int values[];` | A pointer to the first element |

They are generated with the syntax `FFI::Struct` uses for arrays. The length is left out if the header does not say what it is:

```ruby
attach_variable :Values, :values, [:int, 3]
attach_variable :Name, :name, [:char]
```

`read_string` stops at the null byte that ends the text. For other arrays of unknown length you have to know how many elements there are, FFI does not check it:

```ruby
MyLibrary.Name.read_string
MyLibrary.Values.read_array_of_int(3)
```

FFI itself does not support arrays in `attach_variable`. When a header has array variables, `ruby-bindgen` also writes `ffi_array_variables.rb`, which adds that to FFI, and the project file loads it. Ship that file with your bindings. It does not depend on `ruby-bindgen`. If you load the content files yourself, instead of through the project file, load it first.

## Struct Layout

`FFI::Struct` places fields using natural alignment and does not support bitfields. `ruby-bindgen` compares that with the layout libclang reports and, if they differ, adds what is needed to match:

| C construct | Generated Ruby |
|-------------|----------------|
| `#pragma pack`, `__attribute__((packed))`, over-aligned structs | `packed N` |
| Bitfields | Fields with a number of bits, such as `:mode, :uint, { bits: 3 }` |
| Anonymous struct and union members | Fields of the containing struct, as in C |

### Bitfields

Bitfields work like any other field:

```c
struct Flags {
  unsigned int mode : 3;
  unsigned int level : 5;
  int count;
};
```

```ruby
class Flags < FFI::Struct
  layout :mode, :uint, { bits: 3 },
         :level, :uint, { bits: 5 },
         :count, :int
end

flags = Flags.new
flags[:mode] = 2
flags[:count] = 10
```

Values that do not fit lose their extra bits, as in C. Enum bitfields use the names of the enum, like other enum fields. Unnamed bitfields are generated with `nil` as their name, because they affect where the next field goes.

FFI itself has no `bits:` option. When a header has bitfields, `ruby-bindgen` also writes `ffi_bitfields.rb`, which adds it to FFI, and the project file loads it. Ship that file with your bindings. It does not depend on `ruby-bindgen`. If you load the content files yourself, instead of through the project file, load it first.

MSVC places bitfields differently from GCC and Clang, and GCC on Windows uses the rules of MSVC for structs but not for unions. `ffi_bitfields.rb` follows the rules of the platform it runs on, so the same bindings work everywhere.

### Flexible array members

A struct can end with an array that has no size, because the struct is allocated with room for as many elements as needed:

```c
struct Message {
  int length;
  char text[];
};
```

These arrays are generated with a length of 0:

```ruby
class Message < FFI::Struct
  layout :length, :int,
         :text, [:char, 0]
end
```

`Message.size` does not include the array, as in C. Elements can be read and written by index, but `to_a`, `each` and `to_s` return nothing because FFI does not know how many there are. To read them all, use the pointer of the struct:

```ruby
offset = Message.offset_of(:text)
message[:text][0]                                          # first element
message.pointer.get_bytes(offset, message[:length])        # all of them
```

FFI does not check the index for structs that come from C, so do not read more elements than there are. To create a struct like this, allocate the memory for the array as well:

```ruby
memory = FFI::MemoryPointer.new(Message.size + 5)
message = Message.new(memory)
message[:length] = 5
memory.put_bytes(Message.offset_of(:text), "hello")
```

### Passing structs by value

FFI uses the generated layout to read and write a struct and to pass a pointer to it. Passing or returning a struct by value also involves [libffi](https://github.com/libffi/libffi), which decides which registers to use. libffi assumes that fields are naturally aligned, so passing a packed struct by value can give the C function the wrong data. On Linux this happens with a packed `struct { char a; double b; }`, for example. Pointers to packed structs work.

If a library has a function like that, write a small C function that takes a pointer instead and call that one from Ruby.

### Platform differences

`FFI::Struct` works out most layouts when the bindings are loaded, so they are right on every platform. The exception is structs that need explicit offsets, for example because they have anonymous members. Their offsets can depend on the platform, because `long` has 32 bits on Windows but 64 bits on Linux and macOS, and because of bitfields. If they do, both layouts are generated:

```ruby
class Record < FFI::Struct
  if FFI::Platform.windows?
    packed 4
    layout :tag, :char, 0,
           :number, :int, 4,
           :letter, :char, 4,
           :count, :long, 8,
           :flag, :uint, { bits: 1, bit_offset: 96 }
  else
    packed 8
    layout :tag, :char, 0,
           :number, :int, 4,
           :letter, :char, 4,
           :count, :long, 8,
           :flag, :uint, { bits: 1, bit_offset: 128 }
  end
end
```

You can generate the bindings on any of these platforms and use them on all of them. You do not need the other platform's compiler or headers. See [Struct Layouts](../architecture.md#struct-layouts) for how `ruby-bindgen` works out the other layout.

If it cannot do so, it prints a [warning](../troubleshooting.md#warning-could-not-determine-the-layout-of) and generates only the layout for the current platform.

This has some limits:

- Both layouts use the pointer size of the platform the bindings are generated on, so 32-bit platforms need their own bindings.
- If the header itself declares different fields per platform, for example with `#ifdef _WIN32`, only the fields for the current platform are generated.
- Packing that has no effect on the current platform is not noticed. For example, `#pragma pack(4)` changes nothing on Windows for a struct with a `char` and a `long`, but it does on Linux, where `long` has 64 bits. Generate the bindings on Linux or macOS if a header packs structs that contain `long`.
- Bitfields need a little-endian machine. Loading a struct with bitfields on a big-endian one raises an error.
- With MinGW, a zero-width bitfield in a packed struct may be placed differently than it is in C.

### Pointers to structs defined later

C code can point to a struct before defining it, but Ruby cannot refer to a class that does not exist yet. These pointers are generated as `:pointer`. Wrap them yourself when needed: `Target.new(record[:field])`.
