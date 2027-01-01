# encoding: UTF-8

require 'tmpdir'

require_relative './abstract_test'

# Loads the generated Ruby and compares every struct and union with the layout
# libclang computes for the platform the tests are running on. Comparing text
# cannot catch a wrong layout: it only shows up as corrupted memory at runtime.
class FfiLayoutTest < AbstractTest
  C_HEADERS = File.join(__dir__, "headers", "c")

  %w[layouts.h structs.h unions.h forward.h functions.h filtering.h version_guards.h
     rename.h sqlite3.h proj.h].each do |header|
    define_method("test_layout_#{header.gsub(/\W/, '_')}") do
      assert_layouts(C_HEADERS, header)
    end
  end

  # Index.h uses types from the other headers, so they have to be loaded first
  def test_layout_clang
    assert_layouts(C_HEADERS, *%w[CXErrorCode CXString CXFile CXSourceLocation CXDiagnostic Index].map { |name| "clang-c/#{name}.h" })
  end

  # Several of these depend on the compiler, so they have no expected output
  STANDARD_TYPES = "typedef __INT64_TYPE__ int64_t;\ntypedef __WCHAR_TYPE__ wchar_t;\n"

  PLATFORM_DEPENDENT = <<~C
    #include "standard_types.h"
    #ifdef _MSC_VER
    #define ALIGNED(n) __declspec(align(n))
    #else
    #define ALIGNED(n) __attribute__((aligned(n)))
    #endif

    struct MixedBitfields { char a; unsigned int b : 7; unsigned char c : 3; short d; long long e : 40; };
    struct SharedUnit { unsigned char a : 3; char b; unsigned int c : 20; char d; };
    struct ALIGNED(16) Aligned { char a; int b; };
    struct HoldsAligned { char a; struct Aligned b; char c; };
    struct AlignedMember { char a; ALIGNED(8) int b; char c; };
    struct Longs { char a; long b; unsigned long c : 9; };
        typedef long Coordinate;
    struct Typedefs { unsigned a : 1; int64_t b; wchar_t c[3]; Coordinate d[2][2]; };
    struct Inner { char a; unsigned b : 3; long c; };
    struct HoldsInner { unsigned a : 1; struct Inner b[2]; struct { long c; char d; } e; struct Inner *f; void (*g)(int); };
    struct AnonymousLong { char a; union { int b; char c; }; long d; unsigned e : 5; unsigned long f : 9; };
    union LongBits { long a; unsigned long b : 5; };
    enum Kind { KIND_A, KIND_B };
    struct EnumBits { char a; enum Kind b : 2; enum Kind c; };
    #pragma pack(push, 1)
    struct PackedBits { unsigned char a : 4; unsigned int b : 12; unsigned int c : 17; char d; };
    struct PackedLong { char a; long b; char c; };
    struct PackedAnonymous { char a; union { int b; double c; }; };
    #pragma pack(pop)
    #pragma pack(push, 4)
    struct PackedFour { char a; double b; long long c; char d; };
    #pragma pack(pop)
  C

  def test_platform_dependent_layouts
    assert_source_layouts(PLATFORM_DEPENDENT)
  end

  # One target's layouts come straight from the header and the other's from
  # LayoutProbe. Which is which depends on the target the header is parsed for,
  # so the result is only the same if the probe gets both of them right.
  def test_bindings_do_not_depend_on_the_platform
    windows, windows_warnings = generate_for("x86_64-pc-windows-msvc", PLATFORM_DEPENDENT)
    linux, linux_warnings = generate_for("x86_64-unknown-linux-gnu", PLATFORM_DEPENDENT)

    assert_match(/if FFI::Platform\.windows\?/, windows)
    assert_equal(windows, linux)
    refute_match(/could not determine/, windows_warnings + linux_warnings)
  end

  def test_macos_and_linux_layouts_are_the_same
    macos, = generate_for("arm64-apple-darwin", PLATFORM_DEPENDENT)
    linux, = generate_for("x86_64-unknown-linux-gnu", PLATFORM_DEPENDENT)
    assert_equal(linux, macos)
  end

  def test_mingw_and_msvc_layouts_are_the_same
    mingw, = generate_for("x86_64-w64-windows-gnu", PLATFORM_DEPENDENT)
    msvc, = generate_for("x86_64-pc-windows-msvc", PLATFORM_DEPENDENT)
    assert_equal(msvc, mingw)
  end

  # Two members with different alignments cannot be told apart
  def test_layout_that_cannot_be_reproduced
    source = <<~C
      struct Odd {
        char a;
        __attribute__((aligned(8))) char b;
        __attribute__((aligned(32))) char c;
      };
    C
    bindings, = generate_for("x86_64-pc-windows-msvc", source)
    assert_match(/could not determine the layout of Odd on other platforms/, generate_for("x86_64-pc-windows-msvc", source).last)
    assert_match(/could not determine the layout of Odd on Windows/, generate_for("x86_64-unknown-linux-gnu", source).last)
    refute_match(/windows\?/, bindings)
    assert_source_layouts(source)
  end

  def test_versioned_platform_dependent_struct
    bindings, source = assert_source_layouts("struct Both { char a; union { int b; char c; }; long d; long added; };",
                                             version_check: "library_version",
                                             symbols: { versions: { 20000 => ["Both::added"] } })
    assert_equal(2, source.scan("if FFI::Platform.windows?").length)
    assert_includes(bindings::Both.members, :added)
  end

  def test_natural_layouts_are_not_annotated
    _, source = assert_source_layouts("struct Plain { char a; double b; short c; };")
    refute_match(/packed|self\.size|, 0/, source)
  end

  def test_bitfield_values
    bindings, = assert_source_layouts(<<~C)
      #include <stdbool.h>
      enum Level { LOW, HIGH = 3 };
      struct Bits { unsigned a : 3; int b : 5; unsigned c : 24; enum Level d : 3; bool e : 1; unsigned long long f : 64; };
    C

    bits = bindings::Bits.new
    assert_equal([0, 0, 0, :LOW, false, 0], [bits[:a], bits[:b], bits[:c], bits[:d], bits[:e], bits[:f]])

    bits[:a] = 5
    bits[:b] = -7
    bits[:c] = 0xabcdef
    bits[:d] = :HIGH
    bits[:e] = true
    bits[:f] = 0xfedcba9876543210
    assert_equal([5, -7, 0xabcdef, :HIGH, true, 0xfedcba9876543210], [bits[:a], bits[:b], bits[:c], bits[:d], bits[:e], bits[:f]])

    # Changing one field leaves its neighbors alone, and extra bits are dropped
    bits[:a] = 0xff
    bits[:e] = false
    assert_equal([7, -7, 0xabcdef, :HIGH, false, 0xfedcba9876543210], [bits[:a], bits[:b], bits[:c], bits[:d], bits[:e], bits[:f]])
  end

  def test_enum_bitfield_sign
    bindings, = assert_source_layouts(<<~C)
      enum Full { ZERO, ONE, TWO, THREE };
      enum Negative { MINUS = -1, NONE, PLUS };
      struct Enums { enum Full full : 2; enum Negative negative : 2; };
    C

    enums = bindings::Enums.new
    enums[:full] = :THREE
    enums[:negative] = :MINUS
    assert_equal([:THREE, :MINUS], [enums[:full], enums[:negative]])
  end

  # The bytes themselves must be where C puts them, not just round trip
  def test_bitfield_memory
    bindings, = assert_source_layouts("struct Bits { unsigned a : 3; unsigned b : 5; unsigned c : 12; };")

    bits = bindings::Bits.new
    bits[:a] = 0b101
    bits[:b] = 0b10011
    bits[:c] = 0xabc
    assert_equal([0b10011101 | (0xabc << 8)], bits.to_ptr.read_bytes(4).unpack("V"))
  end

  # In a packed struct, 64 bits can be spread over nine bytes
  def test_bitfields_that_do_not_fit_an_integer
    bindings, = assert_source_layouts(<<~C)
      #pragma pack(push, 1)
      struct Odd { unsigned a : 4; unsigned b : 20; };
      struct Wide { unsigned char a : 4; unsigned long long b : 64; };
      #pragma pack(pop)
    C

    wide = bindings::Wide.new
    wide[:a] = 9
    wide[:b] = 0xfedcba9876543210
    assert_equal([9, 0xfedcba9876543210], [wide[:a], wide[:b]])
  end

  # An array without a size at the end of a struct takes no space, but does affect
  # the alignment
  def test_flexible_arrays
    _, source = assert_source_layouts(<<~C)
      struct Item { short x; short y; };
      struct Ints { char n; int data[]; };
      struct Chars { double n; char tag; char data[]; };
      struct ConstChars { int n; const char data[]; };
      struct Items { char n; struct Item data[]; };
      struct Pointers { char n; struct Item *data[]; };
      struct Rows { char n; int data[][3]; };
      struct Bits { unsigned a : 3; int data[]; };
      struct Anonymous { char n; union { int i; char c; }; long long data[]; };
      #pragma pack(push, 1)
      struct Packed { char n; int data[]; };
      #pragma pack(pop)
    C

    assert_match(/class Ints .*?layout :n, :char,\s+:data, \[:int, 0\]\n/m, source)
    assert_match(/class Chars .*?:data, \[:char, 0\]\n/m, source)
    assert_match(/class ConstChars .*?:data, \[:char, 0\]\n/m, source)
    refute_match(/class Ints [^e]*packed/, source)
  end

  def test_flexible_array_values
    bindings, = assert_source_layouts(<<~C)
      struct Ints { int n; int data[]; };
      struct Chars { int n; char data[]; };
    C

    memory = FFI::MemoryPointer.new(bindings::Ints.size + 3 * 4)
    memory.put_array_of_int(0, [3, 10, 20, 30])
    ints = bindings::Ints.new(memory)
    ints[:data][1] = 25
    assert_equal([10, 25, 30], Array.new(ints[:n]) { |index| ints[:data][index] })
    assert_raises(IndexError) { ints[:data][3] }

    memory = FFI::MemoryPointer.new(bindings::Chars.size + 6)
    memory.put_string(4, "hello")
    chars = bindings::Chars.new(memory)
    assert_equal("e".ord, chars[:data][1])
    assert_equal("hello", chars.pointer.get_string(bindings::Chars.offset_of(:data)))
  end

  # The same bindings work everywhere without spelling out either layout
  def test_bitfields_do_not_need_offsets
    _, source = assert_source_layouts("struct Bits { char a; unsigned b : 1; unsigned : 0; long c : 9; void *d; };")
    refute_match(/packed|windows\?|bit_offset/, source)
    assert_match(/:b, :uint, \{ bits: 1 \},\s+nil, :uint, \{ bits: 0 \},\s+:c, :long, \{ bits: 9 \}/, source)
  end


  # Fields keep their declared order even if an earlier one is newer
  def test_versioned_field_order
    _, source = assert_source_layouts("struct Versioned { int a; int added; double b; };",
                                      version_check: "library_version",
                                      symbols: { versions: { 20000 => ["Versioned::added"] } })
    assert_match(/layout :a, :int,\s+:added, :int,\s+:b, :double/, source)
  end

  def test_versioned_packed_struct
    bindings, source = assert_source_layouts(<<~C, version_check: "library_version", symbols: { versions: { 20000 => ["Packed::added"] } })
      #pragma pack(push, 1)
      struct Packed { char a; int b; short added; };
      #pragma pack(pop)
    C
    assert_equal(7, bindings::Packed.size)
    assert_equal(2, source.scan("packed 1").length)
  end

  private

  # Generate bindings as if running on another platform
  def generate_for(target, source)
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "inline.h"), source)
      File.write(File.join(dir, "standard_types.h"), STANDARD_TYPES)
      config = load_config(C_HEADERS)
      config[:match] = ["inline.h"]
      config[:project] = "layout"
      config[:clang_args] = ["--target=#{target}"]

      outputter = RubyBindgen::TestOutputter.new(dir)
      generator = RubyBindgen::Generators::FFI.new(RubyBindgen::Inputter.new(dir, config[:match]), outputter, config)
      _, warnings = capture_io { generator.generate }
      [outputter.output_paths.find { |path, _| path.end_with?("inline.rb") }.last, warnings]
    end
  end

  def assert_source_layouts(source, **overrides)
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "inline.h"), source)
      File.write(File.join(dir, "standard_types.h"), STANDARD_TYPES)
      assert_layouts(dir, "inline.h", **overrides)
    end
  end

  def assert_layouts(dir, *headers, **overrides)
    config = load_config(C_HEADERS)
    config[:match] = headers
    config[:project] = "layout"
    config[:module] = "Bindings"
    overrides.each { |key, value| config[key] = value }

    Dir.mktmpdir do |output|
      outputter = RubyBindgen::TestOutputter.new(output)
      generator = RubyBindgen::Generators::FFI.new(RubyBindgen::Inputter.new(dir, headers), outputter, config)
      records = []
      generator.define_singleton_method(:visit_translation_unit) do |unit, path, relative_path|
        super(unit, path, relative_path)
        records.concat(FfiLayoutTest.records(self, unit.cursor))
      end
      capture_io { generator.generate }

      # Skip the project file, which loads the C library, and what it requires
      source = outputter.output_paths.reject { |path, _| path.end_with?("layout_ffi.rb", "layout_version.rb", "ffi_bitfields.rb", "ffi_array_variables.rb") }.values.join("\n")
      bindings = load_bindings(source)
      mismatches = records.flat_map { |record| layout_mismatches(bindings, record) }
      assert_empty mismatches, mismatches.join("\n") + "\n" + source
      [bindings, source]
    end
  end

  # Every record in the header with the layout libclang reports for it
  def self.records(generator, root)
    root.find_by_kind(true, :cursor_struct, :cursor_union).filter_map do |cursor|
      next unless generator.translation_unit_file?(cursor)
      next if cursor.opaque_declaration? || cursor.forward_declaration?
      next if cursor.anonymous? && !cursor.anonymous_definer

      fields = cursor.find_by_kind(false, :cursor_field_decl).reject { |f| f.spelling.empty? }.map do |field|
        { name: field.ruby_name.to_sym, offset: field.offset_of_field, width: field.bitfield? ? field.bitwidth : nil }
      end
      { name: cursor.ruby_name, size: cursor.type.sizeof, alignment: cursor.type.alignof, fields: fields }
    end
  end

  # Evaluate generated bindings without needing the C library they describe
  def load_bindings(source)
    @@count = (defined?(@@count) ? @@count : 0) + 1
    sandbox = Object.const_set("LayoutSandbox#{@@count}", Module.new)
    bindings = sandbox.const_set(:Bindings, Module.new)
    bindings.extend(::FFI::Library)
    bindings.define_singleton_method(:library_version) { 99_999_999 }
    bindings.define_singleton_method(:version_guards_version) { 99_999_999 }
    bindings.define_singleton_method(:attach_function) { |*| }
    bindings.define_singleton_method(:attach_variable) { |*| }
    sandbox.module_eval(source)
    bindings
  end

  def layout_mismatches(bindings, record)
    return ["#{record[:name]} was not generated"] unless bindings.const_defined?(record[:name], false)

    klass = bindings.const_get(record[:name], false)
    result = []
    result << "#{record[:name]} size: expected #{record[:size]}, got #{klass.size}" unless klass.size == record[:size]
    return result if record[:fields].empty?

    unless klass.alignment == record[:alignment]
      result << "#{record[:name]} alignment: expected #{record[:alignment]}, got #{klass.alignment}"
    end
    record[:fields].each do |field|
      if field[:width]
        bitfield = klass.layout.bitfield(field[:name])
        actual = bitfield && [bitfield.bit_offset, bitfield.bits]
        expected = field.values_at(:offset, :width)
        result << "#{record[:name]}.#{field[:name]} bitfield: expected #{expected}, got #{actual.inspect}" unless actual == expected
        next
      end

      if !klass.members.include?(field[:name])
        result << "#{record[:name]}.#{field[:name]} is missing"
      elsif klass.offset_of(field[:name]) * 8 != field[:offset]
        result << "#{record[:name]}.#{field[:name]} offset: expected #{field[:offset] / 8}, got #{klass.offset_of(field[:name])}"
      end
    end
    result
  end
end
