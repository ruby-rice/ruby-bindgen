module RubyBindgen
  module Generators
    class FFI
      # Works out how to describe a C struct or union to FFI::Struct so that it
      # has the same layout the C compiler gave it.
      #
      # FFI lays fields out using natural alignment. That is wrong for packed or
      # over-aligned records, bitfields and anonymous members, and nothing fails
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

          def byte_offset
            bit_offset / 8
          end
        end

        # An integer that holds one or more neighboring bitfields
        Storage = Data.define(:name, :byte_offset, :size, :fields) do
          def version
            fields.first.version
          end

          # Position of the field's lowest bit within the integer
          def shift(field)
            field.bit_offset - byte_offset * 8
          end
        end

        STORAGE_SIZES = [1, 2, 4, 8].freeze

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
          @mode ||= if !known?
                      :natural
                    elsif bitfields.empty? && matches?(simulate(@fields))
                      :natural
                    elsif bitfields.empty? && offsets_match?(simulate(@fields, alignment))
                      :packed
                    else
                      :explicit
                    end
        end

        # Fields and bitfield storage to emit for a version, in layout order
        def entries(version: nil)
          visible = visible_fields(version)
          return visible if mode != :explicit

          plain = visible.reject(&:bitfield?)
          (plain + storage.select { |unit| visible_version?(unit.version, version) })
            .each_with_index
            .sort_by { |entry, index| [entry.byte_offset, index] }
            .map(&:first)
        end

        # Size to emit, or nil if FFI already ends up with the right one. FFI pads
        # the end of the last field to the alignment, so this is only needed if
        # the record ends with something that has no field, like unnamed bitfields.
        def explicit_size(version: nil)
          return nil if mode == :natural
          # libclang only knows the size of the newest version
          return nil if visible_fields(version).length != @fields.length

          size = @measured.type.sizeof
          size == align(end_of(entries(version: version)), alignment) ? nil : size
        end

        # Integers that together cover every bitfield
        def storage
          @storage ||= bitfields.group_by(&:version).values.flat_map { |group| pack_bitfields(group) }
                                .each_with_index.map { |unit, index| unit.with(name: "_bitfields_#{index}") }
        end

        # Bitfields that no integer inside the record can hold
        def unsupported_bitfields
          bitfields - storage.flat_map(&:fields)
        end

        # Older versions reuse the offsets of the newest one. That only works if
        # fields were added at the end.
        def versions_reordered?
          return false if mode != :explicit || union?

          ordered = @fields.sort_by(&:bit_offset).map { |field| field.version || 0 }
          ordered != ordered.sort
        end

        private

        def bitfields
          @fields.select(&:bitfield?)
        end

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
            next [] if child.bitfield? && child.spelling.empty?

            [child]
          end
        end

        def offset_of(field)
          # offset_of_field is relative to the anonymous record a field is in
          field.semantic_parent == @measured ? field.offset_of_field : @measured.type.canonical.offsetof(field.spelling)
        end

        # Follow FFI::StructLayoutBuilder. Returns offsets, size and alignment.
        def simulate(fields, packed = nil)
          size = 0
          max_alignment = packed || 1
          offsets = fields.map do |field|
            field_alignment = packed ? [packed, field.alignment].min : field.alignment
            offset = union? ? 0 : align(size, field_alignment)
            max_alignment = [max_alignment, field.alignment].max unless packed
            size = [size, offset + field.size].max
            offset
          end
          [offsets, packed ? size : align(size, max_alignment), max_alignment]
        end

        def matches?(simulated)
          return true if @fields.empty?

          offsets_match?(simulated) && simulated[1] == @measured.type.sizeof && simulated[2] == alignment
        end

        def offsets_match?(simulated)
          simulated[0] == @fields.map(&:byte_offset)
        end

        def end_of(entries)
          entries.map { |entry| entry.byte_offset + entry.size }.max || 0
        end

        def align(offset, alignment)
          (offset + alignment - 1) / alignment * alignment
        end

        # Put neighboring bitfields in the same integer for as long as one fits
        def pack_bitfields(fields)
          units = []
          fields.sort_by(&:bit_offset).each do |field|
            merged = units.last && build_storage(units.last.fields + [field])
            if merged
              units[-1] = merged
            elsif (unit = build_storage([field]))
              units << unit
            end
          end
          units
        end

        # The smallest integer that covers the fields and stays inside the record
        def build_storage(fields)
          first = fields.map(&:bit_offset).min / 8
          last = fields.map { |field| (field.bit_offset + field.bit_width + 7) / 8 }.max
          record_size = @measured.type.sizeof

          size = STORAGE_SIZES.find { |candidate| candidate >= last - first && candidate <= record_size }
          return nil unless size

          Storage.new(name: nil, byte_offset: [first, record_size - size].min, size: size, fields: fields)
        end
      end
    end
  end
end
