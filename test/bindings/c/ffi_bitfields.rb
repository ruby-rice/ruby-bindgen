# Bitfield support for FFI::Struct and FFI::Union. Give a field a number of bits
# to make it a bitfield:
#
#   class Flags < FFI::Struct
#     layout :mode,  :uint, { bits: 3 },
#            :level, :uint, { bits: 5 },
#            :count, :int
#   end
#
#   flags[:mode] = 2
#
# Bitfields are placed the way C compilers do it on the current platform. Use nil
# as the name of an unnamed bitfield. To place a bitfield yourself, add its offset
# in bits: { bits: 3, bit_offset: 35 }.
#
# This extends FFI and does not depend on ruby-bindgen, which copies it next to
# the bindings that need it. It does nothing if FFI has bitfields.

require 'ffi'

unless FFI::StructLayoutBuilder.method_defined?(:add_bitfield)
  module FFI
    class StructLayout
      # A field that uses some of the bits of an integer, boolean or enum
      class Bitfield
        SIGNED_TYPES = [Type::INT8, Type::INT16, Type::INT32, Type::INT64, Type::LONG].freeze

        attr_reader :name, :type, :bit_offset, :bits

        def initialize(name, type, bit_offset, bits)
          @name = name
          @type = type
          @bit_offset = bit_offset
          @bits = bits
        end

        # The first byte that contains part of the field
        def offset
          @bit_offset / 8
        end

        # The number of bytes that contain part of the field
        def size
          (@bit_offset % 8 + @bits + 7) / 8
        end

        def get(pointer)
          value = read(pointer) >> shift & mask
          value -= 1 << @bits if signed? && value[@bits - 1] == 1

          if native_type == Type::BOOL
            value != 0
          elsif @type.is_a?(Type::Mapped)
            @type.from_native(value, nil)
          else
            value
          end
        end

        def put(pointer, value)
          value = @type.to_native(value, nil) if @type.is_a?(Type::Mapped)
          value = value ? 1 : 0 if native_type == Type::BOOL

          bytes = read(pointer) & ~(mask << shift) | (Integer(value) & mask) << shift
          pointer.put_array_of_uint8(offset, ::Array.new(size) { |index| bytes >> index * 8 & 0xff })
        end

        private

        def shift
          @bit_offset % 8
        end

        def mask
          (1 << @bits) - 1
        end

        # Only touch bytes that contain the field, which can be more than any
        # integer has if the struct is packed
        def read(pointer)
          pointer.get_array_of_uint8(offset, size).each_with_index.sum { |byte, index| byte << index * 8 }
        end

        def native_type
          @type.is_a?(Type::Mapped) ? @type.native_type : @type
        end

        # Compilers disagree on whether enums are signed, so the highest value of
        # an enum that just fits would be negative on some of them
        def signed?
          enum = @type.converter if @type.is_a?(Type::Mapped)
          return enum.symbol_map.values.any?(&:negative?) if enum.is_a?(FFI::Enum)

          SIGNED_TYPES.include?(native_type)
        end
      end

      # Adds bitfields to a layout. The fields of the layout itself are only the
      # integers that hold them, because FFI has to describe the struct to libffi
      # without overlapping fields.
      module Bitfields
        def initialize(fields, size, alignment, members = nil, bitfields = nil)
          @members = members
          @bitfields = bitfields
          super(fields, size, alignment)
        end

        def members
          @members || super
        end

        def [](name)
          bitfield(name) || super
        end

        def bitfield(name)
          @bitfields && @bitfields[name]
        end
      end
      prepend Bitfields
    end

    # The rules C compilers use to place bitfields
    class BitfieldAllocator
      attr_reader :size, :alignment

      # Some Rubies for MinGW are built with Clang, for example those for ARM. Clang uses
      # the rules of MSVC for unions too.
      GCC_ON_WINDOWS = RbConfig::CONFIG["host_os"].match?(/mingw|cygwin|msys/) &&
                       RbConfig::CONFIG.values_at("CC", "CC_VERSION_MESSAGE").grep(/clang/).empty?

      # msvc::           Use the rules of MSVC instead of those of GCC and Clang
      # align_unnamed::  Unnamed bitfields affect the alignment of the struct
      # mingw::          Use the rules of GCC on Windows, which are those of MSVC for
      #                  structs but not for unions. Overrides the other two.
      def initialize(msvc: Platform.windows?, align_unnamed: Platform::ARCH.match?(/aarch64|arm/) && !Platform.mac?,
                     mingw: GCC_ON_WINDOWS, union: false, packed: nil)
        @msvc = mingw ? !union : msvc
        @align_unnamed = mingw || align_unnamed
        @align_zero_width = !mingw && align_unnamed
        @union = union
        @packed = packed
        @size = 0
        @alignment = 1
        reset(0)
      end

      # Call this after adding a normal field. Size is the end of that field.
      def reset(size)
        @size = size
        @bit = size * 8
        @unit = nil # Size of the integer MSVC is filling
        @free = 0   # Bits left in it
      end

      # Returns the offset of the bitfield in bits
      def place(type_size, type_alignment, bits, named: true)
        raise ArgumentError, "#{bits} bits do not fit in #{type_size} bytes" unless bits.between?(0, type_size * 8)

        @msvc ? place_msvc(type_size, type_alignment, bits) : place_gcc(type_size, type_alignment, bits, named)
      end

      private

      # Use the next free bit, unless the field would then cross a boundary of its
      # type. Packed structs ignore those boundaries.
      def place_gcc(type_size, type_alignment, bits, named)
        unit = type_size * 8
        offset = @union ? 0 : @bit
        if bits.zero? || (!@packed && offset % (type_alignment * 8) + bits > unit)
          offset = align(offset, type_alignment * 8)
        end

        @bit = offset + bits
        @size = [@size, (@bit + 7) / 8].max
        if named || (bits.zero? ? @align_zero_width : @align_unnamed)
          # Packing does not apply to zero-width bitfields
          @alignment = [@alignment, bits.zero? ? type_alignment : packed(type_alignment)].max
        end
        offset
      end

      # Allocate a whole integer and fill it with the bitfields that follow, for
      # as long as they fit and their types have the same size
      def place_msvc(type_size, type_alignment, bits)
        # A zero-width bitfield only means something after another bitfield
        return @size * 8 if bits.zero? && @unit.nil?

        if bits.positive? && !@union && @unit == type_size && bits <= @free
          offset = @size * 8 - @free
          @free -= bits
          return offset
        end

        # Bitfields do not affect the alignment of a union
        @alignment = [@alignment, packed(type_alignment)].max unless @union
        start = @union ? 0 : align(@size, packed(type_alignment))
        if bits.zero?
          reset(@union ? @size : start)
        else
          @size = [@size, start + type_size].max
          @unit = type_size
          @free = type_size * 8 - bits
        end
        start * 8
      end

      def packed(alignment)
        @packed ? [@packed, alignment].min : alignment
      end

      def align(offset, alignment)
        (offset + alignment - 1) / alignment * alignment
      end
    end

    class StructLayoutBuilder
      module Bitfields
        def add(name, type, offset = nil)
          super.tap { @allocator&.reset(@size) }
        end

        # Add a bitfield to the builder
        def add_bitfield(name, type, bits:, bit_offset: nil)
          raise NotImplementedError, "Bitfields are not supported on big-endian platforms" if Platform::BYTE_ORDER == Platform::BIG_ENDIAN

          if bit_offset
            @size = [@size, (bit_offset + bits + 7) / 8].max
            alignment = type.alignment
          else
            unless @allocator
              @allocator = BitfieldAllocator.new(union: @union, packed: @packed || nil)
              @allocator.reset(@size)
            end
            bit_offset = @allocator.place(type.size, type.alignment, bits, named: !name.nil?)
            @size = @allocator.size
            alignment = @allocator.alignment
          end
          @alignment = [@alignment, alignment].max unless @packed

          (@bitfields ||= []) << StructLayout::Bitfield.new(name, type, bit_offset, bits)
          self
        end

        def build
          return super unless @bitfields

          named = @bitfields.select(&:name)
          members = (@fields + named).each_with_index.sort_by { |field, index| [field.offset, index] }.map { |field, _| field.name }
          fields = (@fields + bitfield_storage).each_with_index.sort_by { |field, index| [field.offset, index] }.map(&:first)
          size = @packed ? @size : align(@size, @alignment)

          layout = StructLayout.new(fields, size, @alignment, members, named.to_h { |field| [field.name, field] })
          layout.__union! if @union
          layout
        end

        private

        STORAGE_TYPES = [Type::UINT64, Type::UINT32, Type::UINT16, Type::UINT8].freeze

        # Integers that cover the bitfields without overlapping any other field
        def bitfield_storage
          storage = []
          position = 0
          @bitfields.reject { |field| field.bits.zero? }.sort_by(&:bit_offset).each do |field|
            limit = @union ? @size : @fields.map(&:offset).select { |offset| offset > field.offset }.min || @size
            position = 0 if @union
            position = [position, field.offset].max
            while position < field.offset + field.size
              type = STORAGE_TYPES.find { |candidate| position % candidate.size == 0 && position + candidate.size <= limit } || Type::UINT8
              storage << StructLayout::Number.new(:"_bitfields_#{storage.length}", position, type)
              position += type.size
            end
          end
          storage
        end
      end
      prepend Bitfields
    end

    class Struct
      # Only used by structs that have bitfields
      module BitfieldAccess
        def [](name)
          field = layout.bitfield(name)
          field ? field.get(pointer) : super
        end

        def []=(name, value)
          field = layout.bitfield(name)
          field ? field.put(pointer, value) : super
        end
      end

      module BitfieldLayout
        private

        def array_layout(builder, spec)
          return super if spec.none?(Hash)

          spec = spec.dup
          until spec.empty?
            name, type = spec.shift(2)
            options = spec.first.is_a?(Integer) || spec.first.is_a?(Hash) ? spec.shift : nil
            if options.is_a?(Hash)
              builder.add_bitfield(name, find_field_type(type), **options)
            else
              builder.add(name, find_field_type(type), options)
            end
          end
          prepend BitfieldAccess
        end
      end
      singleton_class.prepend BitfieldLayout
    end
  end
end
