require 'ruby-bindgen/refinements/ffi_bitfields'

module RubyBindgen
  module Generators
    class FFI
      # Works out how to describe a C struct or union to FFI::Struct so that it
      # has the same layout the C compiler gave it.
      #
      # FFI lays fields out using natural alignment, and bitfields by the rules of
      # the current compiler (see refinements/ffi_bitfields.rb). That is wrong for
      # packed or over-aligned records and anonymous members, and nothing fails
      # when it is wrong: reads and writes just hit the wrong memory. So compare
      # what FFI would do with what libclang reports and add only what is needed:
      #
      #   :natural   FFI already gets it right, emit nothing extra
      #   :packed    natural order, but with a smaller alignment
      #   :explicit  every field needs its offset spelled out
      class RecordLayout
        # A field in the record. Offsets are in bits from the start of the
        # outermost record, so members of anonymous records can be flattened.
        Field = Data.define(:cursor, :bit_offset, :bit_width, :size, :alignment, :version) do
          def bitfield?
            !bit_width.nil?
          end

          def named?
            !cursor.spelling.empty?
          end

          def byte_offset
            bit_offset / 8
          end

          # The first byte after the field
          def end_offset
            bitfield? ? (bit_offset + bit_width + 7) / 8 : byte_offset + size
          end
        end

        attr_reader :cursor, :fields

        # The block returns the version guard, or nil, for a field cursor. Pass
        # measured to take the sizes and offsets from another cursor with the
        # same fields, see LayoutProbe.
        def initialize(cursor, measured: cursor)
          @cursor = cursor
          @measured = measured
          @fields = collect_fields(cursor).zip(collect_fields(measured)).map do |field, source|
            Field.new(cursor: field, bit_offset: offset_of(source),
                      bit_width: source.bitfield? ? source.bitwidth : nil,
                      size: [source.type.sizeof, 0].max, # A flexible array member has no size
                      alignment: source.type.alignof,
                      version: block_given? ? yield(field) : nil)
          end
        end

        def union?
          @cursor.kind == :cursor_union
        end

        def alignment
          @measured.type.alignof
        end

        def mode
          @mode ||= if !known? || natural?
                      :natural
                    elsif offsets_match?(simulate(alignment))
                      :packed
                    else
                      :explicit
                    end
        end

        # Fields to emit for a version. Unnamed bitfields only matter if FFI has to
        # work out the offsets of the fields after them.
        def entries(version: nil)
          fields = visible_fields(version)
          mode == :explicit ? fields.select(&:named?) : fields
        end

        # Size to emit, or nil if FFI already ends up with the right one
        def explicit_size(version: nil)
          return nil if mode == :natural
          # libclang only knows the size of the newest version
          return nil if visible_fields(version).length != @fields.length

          # FFI pads the end of the last field to the alignment
          last = mode == :packed ? simulate(alignment)[1] : entries(version: version).map(&:end_offset).max || 0
          size = @measured.type.sizeof
          size == align(last, alignment) ? nil : size
        end

        # Older versions reuse the offsets of the newest one. That only works if
        # fields were added at the end.
        def versions_reordered?
          return false if mode != :explicit || union?

          ordered = @fields.sort_by(&:bit_offset).map { |field| field.version || 0 }
          ordered != ordered.sort
        end

        private

        def known?
          @measured.type.sizeof >= 0 && @fields.all? { |field| field.bit_offset >= 0 }
        end

        def visible_fields(version)
          @fields.select { |field| visible_version?(field.version, version) }
        end

        def visible_version?(field_version, version)
          field_version.nil? || (!version.nil? && field_version <= version)
        end

        # C treats members of an anonymous struct or union as members of the
        # record that contains it
        def collect_fields(record)
          record.find_by_kind(false, :cursor_field_decl, :cursor_struct, :cursor_union).flat_map do |child|
            if child.kind != :cursor_field_decl
              next child.anonymous_record_declaration? ? collect_fields(child) : []
            end
            # libclang does not know where unnamed members of anonymous records are
            next [] if child.spelling.empty? && record != cursor && record != @measured

            [child]
          end
        end

        def offset_of(field)
          # offset_of_field is relative to the anonymous record a field is in
          field.semantic_parent == @measured ? field.offset_of_field : @measured.type.canonical.offsetof(field.spelling)
        end

        # Follow FFI::StructLayoutBuilder. Returns offsets in bits, size and alignment.
        def simulate(packed = nil)
          # The result is compared with libclang, which uses the rules of MSVC for MinGW
          # too, although GCC does not for unions. FFI follows GCC when it loads the bindings.
          bitfields = ::FFI::BitfieldAllocator.new(msvc: msvc?, align_unnamed: align_unnamed?, mingw: false, union: union?, packed: packed)
          size = 0
          max_alignment = packed || 1

          offsets = @fields.map do |field|
            if field.bitfield?
              offset = bitfields.place(field.size, field.alignment, field.bit_width, named: field.named?)
              size = bitfields.size
              max_alignment = [max_alignment, bitfields.alignment].max unless packed
              next offset
            end

            field_alignment = packed ? [packed, field.alignment].min : field.alignment
            offset = union? ? 0 : align(size, field_alignment)
            max_alignment = [max_alignment, field.alignment].max unless packed
            size = [size, offset + field.size].max
            bitfields.reset(size)
            offset * 8
          end
          [offsets, align(size, max_alignment), max_alignment]
        end

        def natural?
          simulated = simulate
          @fields.empty? || (offsets_match?(simulated) && simulated[1] == @measured.type.sizeof && simulated[2] == alignment)
        end

        def offsets_match?(simulated)
          simulated[0].zip(@fields).all? { |offset, field| !field.named? || offset == field.bit_offset }
        end

        def msvc?
          triple.match?(/windows|mingw/)
        end

        def align_unnamed?
          triple.match?(/\A(aarch64|arm)/) && !triple.match?(/apple|darwin/)
        end

        def triple
          @triple ||= @measured.translation_unit.target_triple
        end

        def align(offset, alignment)
          (offset + alignment - 1) / alignment * alignment
        end
      end
    end
  end
end
