# encoding: UTF-8

require 'tmpdir'

require_relative './abstract_test'

# Loads the generated Ruby and compares every struct and union with the layout
# libclang computes for the platform the tests are running on. Comparing text
# cannot catch a wrong layout: it only shows up as corrupted memory at runtime.
class FfiLayoutTest < AbstractTest
  C_HEADERS = File.join(__dir__, "headers", "c")

  %w[layouts.h structs.h unions.h functions.h filtering.h version_guards.h
     rename.h proj.h].each do |header|
    define_method("test_layout_#{header.gsub(/\W/, '_')}") do
      assert_layouts(C_HEADERS, header)
    end
  end

  # Index.h uses types from the other headers, so they have to be loaded first
  def test_layout_clang
    assert_layouts(C_HEADERS, *%w[CXErrorCode CXString CXFile CXSourceLocation CXDiagnostic Index].map { |name| "clang-c/#{name}.h" })
  end

  # Several of these depend on the compiler, so they have no expected output
  def test_platform_dependent_layouts
    assert_source_layouts(<<~C)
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
      #pragma pack(push, 1)
      struct PackedBits { unsigned char a : 4; unsigned int b : 12; unsigned int c : 17; char d; };
      struct PackedAnonymous { char a; union { int b; double c; }; };
      #pragma pack(pop)
      #pragma pack(push, 4)
      struct PackedFour { char a; double b; long long c; char d; };
      #pragma pack(pop)
    C
  end

  def test_natural_layouts_are_not_annotated
    _, source = assert_source_layouts("struct Plain { char a; double b; short c; };")
    refute_match(/packed|self\.size|, 0/, source)
  end

  def test_bitfield_accessors
    bindings, = assert_source_layouts(<<~C)
      #include <stdbool.h>
      enum Level { LOW, HIGH = 3 };
      struct Bits { unsigned a : 3; int b : 5; unsigned c : 24; enum Level d : 3; bool e : 1; unsigned long long f : 64; };
    C

    bits = bindings::Bits.new
    assert_equal([0, 0, 0, 0, false, 0], [bits.a, bits.b, bits.c, bits.d, bits.e, bits.f])

    bits.a = 5
    bits.b = -7
    bits.c = 0xabcdef
    bits.d = 3
    bits.e = true
    bits.f = 0xfedcba9876543210
    assert_equal([5, -7, 0xabcdef, 3, true, 0xfedcba9876543210], [bits.a, bits.b, bits.c, bits.d & 7, bits.e, bits.f])

    # Changing one field leaves its neighbors alone, and extra bits are dropped
    bits.a = 0xff
    bits.e = false
    assert_equal([7, -7, 0xabcdef, 3, false, 0xfedcba9876543210], [bits.a, bits.b, bits.c, bits.d & 7, bits.e, bits.f])
  end

  # The bytes themselves must be where C puts them, not just round trip
  def test_bitfield_memory
    bindings, = assert_source_layouts("struct Bits { unsigned a : 3; unsigned b : 5; unsigned c : 12; };")

    bits = bindings::Bits.new
    bits.a = 0b101
    bits.b = 0b10011
    bits.c = 0xabc
    assert_equal([0b10011101 | (0xabc << 8)], bits.to_ptr.read_bytes(4).unpack("V"))
  end

  def test_bitfield_that_does_not_fit_an_integer
    source = "#pragma pack(push, 1)\nstruct Odd { unsigned a : 4; unsigned b : 20; };\nstruct Wide { unsigned char a : 4; unsigned long long b : 64; };\n#pragma pack(pop)\n"
    bindings, = assert_source_layouts(source)
    assert_equal(bindings::Wide.size, bindings::Wide.new.to_ptr.size)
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

  def assert_source_layouts(source, **overrides)
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "inline.h"), source)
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

      # Skip the project file, which loads the C library
      source = outputter.output_paths.reject { |path, _| path.end_with?("layout_ffi.rb", "layout_version.rb") }.values.join("\n")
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
        name = [field[:name], :"#{field[:name]}_"].find { |method| klass.method_defined?(method, false) }
        # Accessors need an integer that covers the field and stays inside the record
        bytes = (field[:offset] % 8 + field[:width] + 7) / 8
        fits = [1, 2, 4, 8].any? { |integer| integer.between?(bytes, record[:size]) }
        result << "#{record[:name]}.#{field[:name]} has no accessor" if fits && !name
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
