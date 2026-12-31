require 'tmpdir'

module RubyBindgen
  module Generators
    class FFI
      # Finds the layout a record has on the other kind of platform, Windows or
      # not Windows, without having that platform's headers.
      #
      # Parsing the original header for another target does not work, because it
      # may include system headers that only support the current one. So write a
      # header with just the record, using nothing but built-in C types, and let
      # libclang lay that out for the other target.
      class LayoutProbe
        class Unsupported < StandardError; end

        # C source that defines a record, after the records it contains
        Definition = Data.define(:type_name, :sources)

        BUILTIN_TYPES = {
          :type_bool => "_Bool",
          :type_char_s => "char", :type_char_u => "char", :type_schar => "signed char", :type_uchar => "unsigned char",
          :type_short => "short", :type_ushort => "unsigned short",
          :type_int => "int", :type_uint => "unsigned int",
          :type_long => "long", :type_ulong => "unsigned long",
          :type_longlong => "long long", :type_ulonglong => "unsigned long long",
          :type_float => "float", :type_double => "double", :type_longdouble => "long double",
          :type_wchar => "__WCHAR_TYPE__", :type_char16 => "__CHAR16_TYPE__", :type_char32 => "__CHAR32_TYPE__",
          :type_pointer => "void *", :type_block_pointer => "void *"
        }.freeze

        # Standard typedefs stand for different types on each platform. For
        # example, int64_t is a long on Linux, which has 32 bits on Windows. Use
        # the macros clang defines for them.
        STANDARD_TYPES = {
          "size_t" => "__SIZE_TYPE__", "ssize_t" => "__PTRDIFF_TYPE__", "ptrdiff_t" => "__PTRDIFF_TYPE__",
          "intptr_t" => "__INTPTR_TYPE__", "uintptr_t" => "__UINTPTR_TYPE__",
          "intmax_t" => "__INTMAX_TYPE__", "uintmax_t" => "__UINTMAX_TYPE__",
          "wchar_t" => "__WCHAR_TYPE__", "time_t" => "__INT64_TYPE__",
          **[8, 16, 32, 64].to_h { |bits| ["int#{bits}_t", "__INT#{bits}_TYPE__"] },
          **[8, 16, 32, 64].to_h { |bits| ["uint#{bits}_t", "__UINT#{bits}_TYPE__"] }
        }.freeze

        def initialize(translation_unit)
          @triple = translation_unit.target_triple
          @index = ::FFI::Clang::Index.new(exclude_declarations_from_pch: false, display_diagnostics: false)
          @definitions = {}
        end

        def windows?
          @triple.match?(/windows|mingw/)
        end

        # A cursor for the record as laid out on the other platform. Returns nil
        # if the record cannot be reproduced.
        def other_platform(record)
          find_record(define(record).sources, record.kind, other_triple)
        rescue Unsupported
          nil
        end

        private

        def other_triple
          architecture = @triple.split("-").first
          windows? ? "#{architecture}-unknown-linux-gnu" : "#{architecture}-pc-windows-msvc"
        end

        # The record being measured always comes last
        def find_record(sources, kind, triple)
          parse(sources.join("\n"), triple).cursor.find_by_kind(false, kind).to_a.last
        end

        def parse(source, triple)
          Dir.mktmpdir do |dir|
            path = File.join(dir, "probe.h")
            File.write(path, source)
            unit = @index.parse_translation_unit(path, ["-xc", "--target=#{triple}"])
            errors = unit.diagnostics.select { |diagnostic| [:error, :fatal].include?(diagnostic.severity) }
            raise Unsupported, errors.first.spelling unless errors.empty?

            unit
          end
        end

        def define(record)
          @definitions[record.usr] ||= begin
            nested = []
            body = render_members(record, nested)
            name = "record_#{@definitions.length}"
            nested.uniq!

            # libclang does not say how a record was packed or aligned, so find
            # a way that gives the layout it has on the current platform
            definition = attributes(record).lazy.map { |pack, attribute| render_record(record, name, body, pack, attribute) }
                                           .find { |candidate| same_layout?(record, nested + [candidate]) }
            raise Unsupported, "cannot reproduce #{record.spelling}" unless definition

            Definition.new(type_name: "#{keyword(record)} #{name}", sources: nested + [definition])
          end
        end

        def attributes(record)
          alignment = "aligned(#{record.type.alignof})"
          packed = record.find_by_kind(false, :cursor_packed_attr).any?
          return [[nil, "packed"], [nil, "packed, #{alignment}"]] if packed

          [nil, alignment].product([nil, 8, 4, 2, 1]).map(&:reverse)
        end

        def same_layout?(record, sources)
          measure(find_record(sources, record.kind, @triple)) == measure(record)
        end

        def measure(record)
          fields = RecordLayout.new(record).fields.map { |field| [field.bit_offset, field.bit_width, field.size] }
          [record.type.sizeof, record.type.alignof, fields]
        end

        def render_record(record, name, body, pack, attribute)
          attribute = attribute ? "__attribute__((#{attribute})) " : ""
          source = "#{keyword(record)} #{attribute}#{name} {\n#{body}};"
          pack ? "#pragma pack(push, #{pack})\n#{source}\n#pragma pack(pop)" : source
        end

        def keyword(record)
          record.kind == :cursor_union ? "union" : "struct"
        end

        def render_members(record, nested, names = (0..).each)
          record.find_by_kind(false, :cursor_field_decl, :cursor_struct, :cursor_union).map do |child|
            if child.kind != :cursor_field_decl
              next "" unless child.anonymous_record_declaration?
              next "#{keyword(child)} {\n#{render_members(child, nested, names)}};\n"
            end

            name = child.spelling.empty? ? "" : "f#{names.next}"
            width = child.bitfield? ? " : #{child.bitwidth}" : ""
            # Nor does it say how a member was aligned, but the record shows it
            aligned = child.find_by_kind(false, :cursor_aligned_attr).any?
            attribute = aligned ? " __attribute__((aligned(#{record.type.alignof})))" : ""
            "#{declare(child.type, name, nested)}#{width}#{attribute};\n"
          end.join
        end

        def declare(type, name, nested)
          while type.declaration.kind == :cursor_typedef_decl
            typedef = type.declaration
            standard = STANDARD_TYPES[typedef.spelling]
            return "#{standard} #{name}" if standard

            if typedef.location.in_system_header? && [:type_long, :type_ulong].include?(type.canonical.kind)
              raise Unsupported, "#{typedef.spelling} may have another size elsewhere"
            end
            type = typedef.underlying_type
          end

          case type.kind
            when :type_constant_array
              return declare(type.element_type, "#{name}[#{type.size}]", nested)
            when :type_incomplete_array
              return declare(type.element_type, "#{name}[]", nested)
          end

          type = type.canonical
          case type.kind
            when :type_enum
              declare(type.declaration.enum_type, name, nested)
            when :type_record
              definition = define(type.declaration)
              nested.concat(definition.sources)
              "#{definition.type_name} #{name}"
            else
              builtin = BUILTIN_TYPES[type.kind] or raise Unsupported, "no C type for #{type.spelling}"
              "#{builtin} #{name}"
          end
        end
      end
    end
  end
end
