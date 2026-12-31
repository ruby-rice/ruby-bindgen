# encoding: UTF-8

require 'open3'
require 'rbconfig'
require 'tmpdir'

require_relative './rice_test_base'
require 'ruby-bindgen/refinements/ffi_bitfields'

class FfiBitfieldsTest < RiceAbstractTest
  # libclang target => [uses MSVC's rules, unnamed bitfields affect alignment]
  TARGETS = {
    "x86_64-pc-windows-msvc" => [true, false],
    "x86_64-unknown-linux-gnu" => [false, false],
    "aarch64-unknown-linux-gnu" => [false, true],
    "arm64-apple-darwin" => [false, false]
  }.freeze

  TYPES = { "char" => 1, "unsigned char" => 1, "short" => 2, "int" => 4, "unsigned" => 4,
            "long" => nil, "long long" => 8, "bool" => 1 }.freeze

  Member = Struct.new(:type, :bits, :named)

  # Bitfield rules have many corner cases, so compare a lot of random records
  # with clang. The seed is fixed to get the same ones every time.
  TARGETS.each do |target, (msvc, align_unnamed)|
    define_method("test_placement_#{target.tr('-', '_')}") do
      random = Random.new(42)
      records = Array.new(500) { random_record(random) }
      source = records.each_with_index.map { |record, index| c_source(record, "S#{index}") }.join("\n")
      parsed, = parse_cpp(source, extra_args: ["--target=#{target}"])
      cursors = parsed.translation_unit.cursor.find_by_kind(false, :cursor_struct, :cursor_union).to_a

      assert_equal(records.length, cursors.length)
      records.zip(cursors) do |record, cursor|
        offsets = cursor.find_by_kind(false, :cursor_field_decl).map { |field| field.offset_of_field unless field.spelling.empty? }
        assert_equal([offsets, cursor.type.sizeof, cursor.type.alignof],
                     place(record, msvc, align_unnamed), "#{target}: #{c_source(record, 'S')}")
      end
    end
  end

  # GCC on Windows uses MSVC's rules for structs but not for unions. libclang uses them
  # for both, so these sizes and alignments were measured with MinGW GCC instead.
  MINGW_UNIONS = [
    # packed, fields, size and alignment
    [nil, [[:a, :uchar], [:b, :uint, { bits: 7 }]], [4, 4]],
    [nil, [[:a, :uchar], [nil, :int, { bits: 20 }]], [4, 4]],
    [nil, [[:a, :uchar], [nil, :int, { bits: 0 }]], [1, 1]],
    [2, [[:a, :uchar], [:b, :uint, { bits: 7 }]], [2, 2]]
  ].freeze

  def test_mingw_unions
    skip "Only GCC on Windows uses these rules" unless FFI::BitfieldAllocator::GCC_ON_WINDOWS

    MINGW_UNIONS.each do |pack, fields, expected|
      klass = Class.new(FFI::Union) do
        packed(pack) if pack
        layout(*fields.flatten(1))
      end
      assert_equal(expected, [klass.size, klass.alignment], "packed: #{pack.inspect}, #{fields}")
    end
  end

  def test_mingw_structs
    skip "Only GCC on Windows uses these rules" unless FFI::BitfieldAllocator::GCC_ON_WINDOWS

    klass = Class.new(FFI::Struct) { layout :a, :uchar, :b, :uint, { bits: 7 } }
    assert_equal([8, 4, 32], [klass.size, klass.alignment, klass.layout.bitfield(:b).bit_offset])
  end

  class Flags < FFI::Struct
    layout :mode, :uint, { bits: 3 },
           :level, :int, { bits: 5 },
           nil, :uint, { bits: 4 },
           :on, :bool, { bits: 1 },
           :count, :int
  end

  def test_bitfields_are_fields
    flags = Flags.new
    flags[:mode] = 5
    flags[:level] = -3
    flags[:count] = 10

    assert_equal([:mode, :level, :on, :count], Flags.members)
    assert_equal([5, -3, false, 10], flags.values)
    assert_equal(0, Flags.offset_of(:level))
  end

  def test_extra_bits_are_dropped
    flags = Flags.new
    flags[:mode] = 0xff
    assert_equal([7, 0], [flags[:mode], flags[:level]])
  end

  def test_other_structs_are_not_affected
    plain = Class.new(FFI::Struct) { layout :a, :int, :b, :int, 8 }

    assert_equal([[:a, 0], [:b, 8]], plain.offsets)
    refute_includes(plain.ancestors, FFI::Struct::BitfieldAccess)
  end

  def test_nested_in_another_struct
    outer = Class.new(FFI::Struct) { layout :tag, :char, :flags, Flags, :list, [Flags, 2] }.new
    outer[:flags][:level] = -4
    assert_equal([-4, 4 + 3 * Flags.size], [outer[:flags][:level], outer.size])
  end

  def test_unknown_field
    assert_raises(ArgumentError) { Flags.new[:missing] }
  end

  def test_too_many_bits
    assert_raises(ArgumentError) { Class.new(FFI::Struct) { layout :a, :uchar, { bits: 9 } } }
  end

  def test_explicit_bit_offset
    klass = Class.new(FFI::Struct) { layout :a, :int, 0, :b, :uint, { bits: 3, bit_offset: 35 } }
    struct = klass.new
    struct[:b] = 5
    assert_equal([8, 5 << 3], [klass.size, struct.to_ptr.get_uint8(4)])
  end

  def test_union
    union = Class.new(FFI::Union) { layout :raw, :uint32, :low, :uint, { bits: 8 } }.new
    union[:raw] = 0x12345678
    assert_equal(0x78, union[:low])
  end

  # libffi must not see overlapping fields when a struct is passed by value
  def test_storage_does_not_overlap
    fields = Flags.layout.fields.map { |field| [field.offset, field.size] }.sort
    fields.each_cons(2) { |(offset, size), (following, _)| assert_operator(offset + size, :<=, following) }
  end

  # Bindings ship with this file, so it cannot depend on ruby-bindgen
  def test_works_without_ruby_bindgen
    script = <<~RUBY
      require ARGV[0]
      flags = Class.new(FFI::Struct) { layout :a, :uint, { bits: 3 }, :b, :uint, { bits: 5 } }.new
      flags[:b] = 9
      print flags[:b], defined?(RubyBindgen::Generators).inspect
    RUBY
    file = File.expand_path("bindings/c/ffi_bitfields.rb", __dir__)
    output, status = Open3.capture2e(RbConfig.ruby, "-e", script, file)
    assert(status.success?, output)
    assert_equal("9nil", output)
  end

  private

  def random_record(random)
    members = Array.new(random.rand(1..7)) do
      type = TYPES.keys.sample(random: random)
      next Member.new(type, nil, true) if random.rand < 0.3

      limit = type == "bool" ? 1 : (TYPES[type] || 4) * 8
      bits = random.rand < 0.08 ? 0 : random.rand(1..limit)
      Member.new(type, bits, bits.positive? && random.rand > 0.18)
    end
    # Compilers do not agree on the size of a record without members
    members << Member.new("int", 5, true) if members.none?(&:named)
    { union: random.rand < 0.12, packed: [nil, nil, 1, 2, 4].sample(random: random), members: members }
  end

  def c_source(record, name)
    members = record[:members].each_with_index.map do |member, index|
      "#{member.type} #{"f#{index}" if member.named}#{" : #{member.bits}" if member.bits};"
    end
    source = "#{record[:union] ? 'union' : 'struct'} #{name} { #{members.join(' ')} };"
    record[:packed] ? "#pragma pack(push, #{record[:packed]})\n#{source}\n#pragma pack(pop)" : source
  end

  def place(record, msvc, align_unnamed)
    allocator = FFI::BitfieldAllocator.new(msvc: msvc, align_unnamed: align_unnamed, mingw: false, union: record[:union], packed: record[:packed])
    size = 0
    alignment = 1
    offsets = record[:members].map do |member|
      type_size = TYPES[member.type] || (msvc ? 4 : 8)
      if member.bits
        offset = allocator.place(type_size, type_size, member.bits, named: member.named)
        size = allocator.size
        next member.named ? offset : nil
      end

      field_alignment = [record[:packed], type_size].compact.min
      offset = record[:union] ? 0 : align(size, field_alignment)
      size = [size, offset + type_size].max
      alignment = [alignment, field_alignment].max
      allocator.reset(size)
      offset * 8
    end
    alignment = [alignment, allocator.alignment].max
    [offsets, align(size, alignment), alignment]
  end

  def align(offset, alignment)
    (offset + alignment - 1) / alignment * alignment
  end
end
