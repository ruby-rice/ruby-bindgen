module RubyBindgen
  module Generators
    class FFI < Generator
    end
  end
end

require_relative 'record_layout'
require_relative 'layout_probe'

module RubyBindgen
  module Generators
    class FFI < Generator
      attr_reader :library_names, :library_versions

      def self.template_dir
        __dir__
      end

      def initialize(inputter, outputter, config)
        super(inputter, outputter, config)
        raise ArgumentError, "FFI format requires the 'project' option" unless @project
        @version_check = config[:version_check]
        @library_names = config[:library_names] || []
        @library_versions = config[:library_versions] || []
        @symbols = RubyBindgen::Symbols.new(config[:symbols] || {})
        raise ArgumentError, "version_check is required when symbols.versions is non-empty" if @symbols.has_versions? && !@version_check
        @library_search_path = config[:library_search_path]
        @export_macros = config[:export_macros] || []
        @module_name = config[:module]
      end

      def generate
        clang_args = @config[:clang_args] || []
        parser = RubyBindgen::Parser.new(@inputter, clang_args, libclang: @config[:libclang])
        symbols_config = @config[:symbols] || {}
        rename_types = RubyBindgen::NameMapper.from_config(symbols_config[:rename_types] || [])
        rename_methods = RubyBindgen::NameMapper.from_config(symbols_config[:rename_methods] || [])
        @namer = RubyBindgen::Namer.new(rename_types, rename_methods)
        ::FFI::Clang::Cursor.namer = @namer
        parser.generate(self)
      end

      # Check if cursor has one of the required export macros in its source text.
      # When export_macros is empty, all symbols pass (no filtering).
      def has_export_macro?(cursor)
        return true if @export_macros.empty?

        source_text = cursor.extent.text
        return false if source_text.nil?
        @export_macros.any? { |macro| source_text.include?(macro) }
      end

      def visit_start
        @generated_files = []
        @refinements = Set.new
      end

      def visit_translation_unit(translation_unit, path, relative_path)
        basename = File.basename(relative_path, ".*").underscore
        relative_path_2 = File.join(File.dirname(relative_path), "#{basename}.rb")

        cursor = translation_unit.cursor
        @layout_probe = LayoutProbe.new(translation_unit)
        @undefined_records = find_records(cursor)
        module_name = @module_name || cursor.ruby_name
        module_parts = module_name.split("::")

        content = render_children(cursor, indentation: module_parts.length * 2)

        result = render_template("translation_unit",
                                 :module_parts => module_parts,
                                 :content => content.rstrip)

        result.gsub!(/\n\n\n/, "\n\n")
        @generated_files << File.join(File.dirname(relative_path), basename)
        self.outputter.write(relative_path_2, result)
      end

      # Records this file will define. Ruby cannot refer to their classes until
      # then, while C can already use pointers to them.
      def find_records(cursor)
        cursor.find_by_kind(true, :cursor_struct, :cursor_union)
              .select { |record| translation_unit_file?(record) && !record.opaque_declaration? }
              .to_set(&:usr)
      end

      def visit_end
        create_project_file
      end

      def create_project_file
        return if @generated_files.empty?

        module_name = @module_name || @project.camelize
        module_parts = module_name.split("::")
        depth = module_parts.length
        library = add_indentation(render_template("library"), depth * 2)

        has_versions = @symbols.has_versions?
        version_file = has_versions ? "#{@project}_version" : nil

        content = render_template("project",
                                  :module_parts => module_parts,
                                  :library => library.rstrip,
                                  :version_file => version_file,
                                  :refinements => @refinements,
                                  :files => @generated_files)

        self.outputter.write("#{@project}_ffi.rb", content)

        create_version_file(module_parts) if version_file
        @refinements.each { |name| create_refinement_file(name) }
      end

      # FFI does not support bitfields, or arrays in attach_variable, so ship the code
      # that adds them. That way the bindings do not depend on ruby-bindgen.
      def create_refinement_file(name)
        path = File.expand_path("../../refinements/#{name}.rb", __dir__)
        self.outputter.write("#{name}.rb", File.read(path, encoding: "UTF-8"))
      end

      def create_version_file(module_parts)
        relative_path = "#{@project}_version.rb"
        full_path = self.outputter.output_path(relative_path)
        return if File.exist?(full_path)

        method_name = @version_check
        depth = module_parts.length
        method_body = add_indentation(render_template("version_method", :method_name => method_name), depth * 2)

        content = render_template("version",
                                  :module_parts => module_parts,
                                  :method_body => method_body.rstrip)
        self.outputter.write(relative_path, content)
      end

      def visit_children(cursor, exclude_kinds: Set.new)
        versions = Hash.new { |h, k| h[k] = [] }
        cursor.each(false) do |child_cursor, parent_cursor|
          if child_cursor.location.in_system_header?
            next :continue
          end

          # Note: from_main_file? doesn't work when -include is used, so manually check.
          unless translation_unit_file?(child_cursor)
            next :continue
          end

          # For some reason child.cursor.public? filters out way too much
          if child_cursor.private? || child_cursor.protected?
            next :continue
          end

          if child_cursor.deleted?
            next :continue
          end

          unless child_cursor.declaration? || child_cursor.kind == :cursor_linkage_spec
            next :continue
          end

          if child_cursor.forward_declaration?
            next :continue
          end

          if exclude_kinds.include?(child_cursor.kind)
            next :continue
          end

          visit_method = self.figure_method(child_cursor)
          if self.respond_to?(visit_method)
            content = visit_declaration(child_cursor)
            version = @symbols.version(child_cursor)
            case content
              when Array
                versions[version] += content
              when String
                versions[version] << content
            end
          end
          next :continue
        end
        versions
      end

      # Types do not know which declaration uses them, so add it to the error.
      # Unnamed declarations cannot be skipped, so report what they are part of.
      def visit_declaration(cursor)
        self.send(figure_method(cursor), cursor)
      rescue UnsupportedError => error
        raise if error.skippable? || (error.cursor && !UnsupportedError.named?(cursor))
        raise UnsupportedError.new(error.reason, cursor)
      end

      def merge_children(versions, indentation: 0, comma: false, strip: false)
        lines = versions.keys.sort_by { |key| key.to_s }.each_with_object([]) do |version, result|
          next unless versions[version]&.any?
          result << "if #{@version_check} >= #{version}" if version
          versions[version].each do |line|
            line = line.rstrip if strip
            line = add_indentation(line, 2) if version
            result << line
          end
          result << "end" if version
        end

        return "" if lines.empty?

        separator = comma ? ",\n" : "\n"
        result = lines.join(separator)
        result = add_indentation(result, indentation) if indentation > 0
        result
      end

      def render_children(cursor, indentation: 0, comma: false, strip: false, exclude_kinds: Set.new)
        versions = visit_children(cursor, exclude_kinds: exclude_kinds)
        merge_children(versions, indentation: indentation, comma: comma, strip: strip)
      end

      def visit_callback(name, parameters, type)
        parameter_types = parameters.map do |parameter|
          if parameter.find_first_by_kind(false, :cursor_type_ref) && parameter.type.is_a?(::FFI::Clang::Types::Pointer)
            ":pointer"
          else
            figure_ffi_type(parameter.type, :callback)
          end
        end
        self.render_callback(name, parameter_types, type.result_type)
      end

      def visit_enum_decl(cursor)
        return if @symbols.skip?(cursor)

        versions = visit_children(cursor)
        has_versioned_constants = versions.keys.any? { |k| !k.nil? }

        if has_versioned_constants
          render_versioned_enum(cursor, versions)
        else
          children = merge_children(versions, indentation: 2, comma: true, strip: true)
          template = cursor.anonymous? ? "enum_decl_anonymous" : "enum_decl"
          self.render_cursor(cursor, template, :children => children)
        end
      end

      def visit_enum_constant_decl(cursor)
        self.render_cursor(cursor,"enum_constant_decl")
      end

      # extern "C" {} — transparent wrapper, recurse into children
      def visit_linkage_spec(cursor)
        versions = visit_children(cursor)
        merge_children(versions)
      end

      def visit_function(cursor)
        return if cursor.availability == :deprecated
        return if @symbols.skip?(cursor)
        return if references_skipped_type?(cursor.type.result_type)
        return if has_skipped_param_type?(cursor)
        return if has_va_list_param?(cursor)
        return unless has_export_macro?(cursor)

        signature = @symbols.override(cursor)
        if signature
          return self.render_cursor(cursor, "function", :parameter_types => nil, :signature => signature)
        end

        result = Array.new
        parameter_types = cursor.find_by_kind(false, :cursor_parm_decl).map do |parameter|
          callback_name = "#{cursor.spelling.underscore}_#{parameter.spelling.underscore}_callback"
          if parameter.type.is_a?(::FFI::Clang::Types::Pointer) && parameter.type.function?
            parameters = parameter.find_by_kind(false, :cursor_parm_decl)
            result << self.visit_callback(callback_name, parameters, parameter.type.pointee)
          end

          if parameter.type.is_a?(::FFI::Clang::Types::Pointer) && parameter.type.function?
            ":#{callback_name}"
          else
            figure_ffi_type(parameter.type, :function)
          end
        end
        parameter_types << ":varargs" if cursor.type.variadic?
        result << self.render_cursor(cursor, "function", :parameter_types => parameter_types, :signature => nil)
        result.join("\n")
      end

      def visit_struct(cursor)
        visit_record(cursor, "struct", [:cursor_struct, :cursor_union])
      end

      # Render a struct or union after everything its layout refers to.
      # nested_kinds is the order in which to render nested records.
      def visit_record(cursor, template, nested_kinds)
        return if cursor.forward_declaration?
        return if cursor.opaque_declaration?
        return if @symbols.skip?(cursor)
        return if cursor.anonymous? && !cursor.anonymous_definer

        result = Hash.new { |h, k| h[k] = [] }
        nested_kinds.each { |kind| render_nested_declarations(cursor, kind, result) }
        render_nested_declarations(cursor, :cursor_enum_decl, result)

        layouts = record_layouts(cursor)
        render_field_callbacks(cursor, layouts.first, result)
        warn_about_layouts(cursor, layouts)

        # A record can point to itself, so it counts as defined inside its own class
        @undefined_records.delete(cursor.usr)
        result[nil] << render_record(cursor, layouts, template)
        merge_children(result)
      end

      # The layouts to generate, Windows first. There is only one if FFI works the
      # layout out itself on every platform.
      def record_layouts(cursor)
        layout = RecordLayout.new(cursor) { |field| @symbols.version(field) }
        return [layout] if layout.mode == :natural && layout.fields.none?(&:bitfield?)

        other_cursor = @layout_probe.other_platform(cursor)
        unless other_cursor
          other = @layout_probe.windows? ? "other platforms" : "Windows"
          warn "Warning: could not determine the layout of #{cursor.ruby_name} on #{other}, so it is only correct on the current platform"
          return [layout]
        end

        other = RecordLayout.new(cursor, measured: other_cursor) { |field| @symbols.version(field) }
        @layout_probe.windows? ? [layout, other] : [other, layout]
      end

      # Render records and enums declared inside a record. Anonymous members
      # have no class of their own, so look inside them.
      def render_nested_declarations(cursor, kind, result)
        cursor.find_by_kind(false, :cursor_struct, :cursor_union, :cursor_enum_decl).each do |child|
          if child.kind != :cursor_enum_decl && child.anonymous_record_declaration?
            render_nested_declarations(child, kind, result)
          elsif child.kind == kind
            content = visit_declaration(child)
            result[@symbols.version(child)] << content if content
          end
        end
      end

      def render_field_callbacks(cursor, layout, result)
        layout.fields.map(&:cursor).each do |field|
          next unless field.type.is_a?(::FFI::Clang::Types::Pointer) && field.type.function?

          parameters = field.find_by_kind(false, :cursor_parm_decl)
          result[nil] << self.visit_callback(field_callback_name(cursor, field), parameters, field.type.pointee)
        end
      end

      def field_callback_name(record, field)
        "#{record.spelling.underscore}_#{field.spelling.underscore}_callback"
      end

      def warn_about_layouts(cursor, layouts)
        if layouts.any?(&:versions_reordered?)
          warn "Warning: #{cursor.ruby_name} has versioned fields before older ones, so its layout is only correct for the newest version"
        end
      end

      # Render the class for a record. If some of its fields only exist in newer
      # versions, render one complete class per version.
      def render_record(cursor, layouts, template)
        thresholds = layouts.first.fields.filter_map(&:version).uniq.sort.reverse
        return render_record_class(cursor, layouts, template) if thresholds.empty?

        lines = thresholds.each_with_index.flat_map do |threshold, index|
          ["#{index.zero? ? "if" : "elsif"} #{@version_check} >= #{threshold}",
           add_indentation(render_record_class(cursor, layouts, template, version: threshold).strip, 2)]
        end

        # Unversioned fields only. There may be none, but the type must still be defined.
        lines << "else"
        lines << add_indentation(render_record_class(cursor, layouts, template).strip, 2)
        lines << "end"
        lines.join("\n")
      end

      # Fields are only rendered per platform if they differ
      def render_record_class(cursor, layouts, template, version: nil)
        fields = layouts.map { |layout| render_layout(cursor, layout, version) }.uniq
        body = fields.length > 1 ? render_platforms(fields) : fields.first
        self.render_cursor(cursor, template, :body => add_indentation(body, 2))
      end

      def render_platforms(contents)
        windows, other = contents.map { |content| add_indentation(content, 2) }
        "if FFI::Platform.windows?\n#{windows}else\n#{other}end\n"
      end

      def render_layout(cursor, layout, version)
        children = layout.entries(version: version).map do |entry|
          if entry.bitfield?
            render_bitfield(entry, layout.mode == :explicit)
          else
            content = render_field(cursor, entry.cursor)
            layout.mode == :explicit ? "#{content}, #{entry.byte_offset}" : content
          end
        end

        render_template("layout",
                        :packed => layout.mode == :natural ? nil : layout.alignment,
                        :size => layout.explicit_size(version: version),
                        :children => children.join(",\n" + " " * 7))
      end

      def render_field(record, field)
        ffi_type = if field.type.is_a?(::FFI::Clang::Types::Pointer)
                     if field.type.function?
                       ":#{field_callback_name(record, field)}"
                     elsif pointer_to_forward_declaration?(field.type)
                       ":pointer"
                     end
                   end
        ffi_type ||= figure_ffi_type(field.type, :structure)
        self.render_cursor(field, "field_decl", ffi_type: ffi_type).rstrip
      end

      def render_bitfield(field, explicit)
        @refinements << "ffi_bitfields"
        name = field.named? ? ":#{field.cursor.ruby_name}" : "nil"
        offset = explicit ? ", bit_offset: #{field.bit_offset}" : ""
        "#{name}, #{figure_ffi_type(field.cursor.type, :structure)}, { bits: #{field.bit_width}#{offset} }"
      end

      def visit_typedef_decl(cursor)
        return if @symbols.skip?(cursor)

        underlying_type = cursor.underlying_type
        canonical_type = underlying_type.canonical

        if [:type_record, :type_enum].include?(canonical_type.kind)
          # Opaque struct/union typedef - emit typedef :pointer
          if canonical_type.declaration.opaque_declaration?
            return render_cursor(cursor, "typedef_decl")
          end
          # Otherwise it's a struct/union/enum we have already rendered - skip
          return
        elsif underlying_type.kind == :type_pointer && underlying_type.function?
          func_type = underlying_type.pointee
          parameter_types = (0...func_type.args_size).map { |i| figure_ffi_type(func_type.arg_type(i), :callback) }
          return render_callback(cursor.ruby_name, parameter_types, func_type.result_type)
        end
        render_cursor(cursor, "typedef_decl")
      end

      def visit_union(cursor)
        visit_record(cursor, "union", [:cursor_union, :cursor_struct])
      end

      def visit_variable(cursor)
        return if @symbols.skip?(cursor)

        if cursor.type.const_qualified?
          tokens = cursor.translation_unit.tokenize(cursor.extent)
          eq_index = tokens.tokens.index { |t| t.spelling == "=" }
          if eq_index && tokens.tokens[eq_index + 1]&.kind == :literal
            return render_cursor(cursor, "constant",
                                 name: cursor.ruby_name,
                                 value: literal_to_ruby(tokens.tokens[eq_index + 1].spelling))
          end
        end

        self.render_cursor(cursor, "variable")
      end

      ARRAY_KINDS = [:type_constant_array, :type_incomplete_array].freeze

      # A variable that is an array holds the elements, not a pointer to them
      def figure_variable_type(type)
        return figure_ffi_type(type) unless ARRAY_KINDS.include?(type.canonical.kind)

        # FFI cannot read an array of arrays. C stores the rows one after another, so
        # int values[2][3] is read as 6 integers.
        element_type = type
        size = 1
        while ARRAY_KINDS.include?(element_type.canonical.kind)
          element_type = element_type.canonical unless ARRAY_KINDS.include?(element_type.kind)
          size *= element_type.size if element_type.kind == :type_constant_array
          element_type = element_type.element_type
        end
        raise UnsupportedError, "FFI does not support variables without a size, #{type.spelling}" if size.zero?

        ffi_type = if element_type.canonical.kind == :type_pointer && element_type.canonical.function?
          ":pointer"
        else
          figure_ffi_element_type(element_type)
        end

        # The header does not say how long an array such as extern const char name[] is
        @refinements << "ffi_array_variables"
        type.canonical.kind == :type_incomplete_array ? "[#{ffi_type}]" : "[#{ffi_type}, #{size}]"
      end

      # Convert a C literal token spelling into something that parses as Ruby.
      # libclang gives us the verbatim source text, so C numeric suffixes
      # (2.5f, 100000L, 42U, 1ULL, 0xABCDuLL) flow through unchanged and break
      # the generated module. Char ('A') and string ("hello") literals are
      # returned as-is — they're already valid Ruby strings.
      #
      # Hex literals need different treatment: f/F are valid hex digits, so
      # 0xff must NOT have its trailing f stripped (would yield 0xf = 15
      # instead of 255). Hex strips integer suffixes only.
      C_INT_SUFFIX   = /(?:[uU][lL]{0,2}|[lL]{1,2}[uU]?)\z/.freeze
      C_FLOAT_SUFFIX = /(?:[uU][lL]{0,2}|[lL]{1,2}[uU]?|[fFlL])\z/.freeze
      def literal_to_ruby(spelling)
        return spelling if spelling.start_with?("'", '"')
        suffix = spelling.match?(/\A[+-]?0[xX]/) ? C_INT_SUFFIX : C_FLOAT_SUFFIX
        spelling.sub(suffix, '')
      end

      def figure_method(cursor)
        name = cursor.kind.to_s.delete_prefix("cursor_")
        "visit_#{name.underscore}".to_sym
      end

      # Check if any parameter is a va_list type, which cannot be constructed from Ruby.
      # va_list representation varies by platform:
      #   Linux x86_64: elaborated(va_list) -> typedef(__builtin_va_list) -> struct __va_list_tag[1]
      #   Other targets: may use __builtin_va_list, __gnuc_va_list, or other forms
      # The typedef declaration spelling is the most reliable check.
      VA_LIST_NAMES = Set.new(%w[va_list __builtin_va_list __gnuc_va_list]).freeze

      def has_va_list_param?(cursor)
        cursor.find_by_kind(false, :cursor_parm_decl).any? do |param|
          type = param.type
          # Check declaration spelling (works for elaborated and typedef types)
          decl = type.declaration
          next true if decl.kind == :cursor_typedef_decl && VA_LIST_NAMES.include?(decl.spelling)

          # Fallback: check canonical type for __va_list_tag (Linux x86_64 array form)
          canonical = type.canonical
          canonical.kind == :type_constant_array &&
            canonical.element_type.kind == :type_record &&
            canonical.element_type.declaration.spelling == "__va_list_tag"
        end
      end

      # Check if any parameter type of a function references a skipped symbol.
      def has_skipped_param_type?(cursor)
        (0...cursor.type.args_size).any? do |i|
          references_skipped_type?(cursor.type.arg_type(i))
        end
      end

      # Check if a type references a skipped symbol (unwrapping pointers).
      def references_skipped_type?(type)
        type = type.intrinsic_type
        decl = type.declaration
        return false if decl.kind == :cursor_no_decl_found
        @symbols.skip?(decl)
      end

      def pointer_to_forward_declaration?(type)
        return false unless type.kind == :type_pointer

        decl = type.pointee.canonical.declaration
        return false if [:cursor_invalid_file, :cursor_no_decl_found].include?(decl.kind)

        decl.opaque_declaration?
      end

      def figure_ffi_type(type, context = nil)
        case type.kind
          when :type_bool
            ":bool"
          when :type_float
            ":float"
          when :type_double
            ":double"
          when :type_int
            ":int"
          when :type_long
            ":long"
          when :type_longlong
            ":long_long"
          when :type_ulong
            ":ulong"
          when :type_ulonglong
            ":ulong_long"
          when :type_uint
            ":uint"
          when :type_short
            ":short"
          when :type_ushort
            ":ushort"
          when :type_char_s
            ":char"
          when :type_uchar, :type_char_u
            ":uchar"
          when :type_schar
            ":int8"
          when :type_wchar
            figure_ffi_type(type.canonical, context)
          when :type_char16
            ":uint16"
          when :type_char32
            ":uint32"
          when :type_longdouble
            ":long_double"
          when :type_int128, :type_uint128
            raise UnsupportedError, "FFI has no 128-bit integer type for #{type.spelling}"
          when :type_void
            ":void"
          when :type_elaborated
            figure_ffi_declared_type(type, context)
          when :type_record
            figure_ffi_record_type(type, context)
          when :type_typedef
            figure_ffi_declared_type(type, context)
          when :type_pointer
            figure_ffi_pointer_type(type, context)
          when :type_enum
            type.declaration.ruby_name
          when :type_constant_array
            case context
              when :structure
                "[#{figure_ffi_element_type(type.element_type)}, #{type.size}]"
              else
                ":pointer"
            end
          when :type_incomplete_array
            # The last field of a struct. FFI does not check the index if the length is 0.
            return "[#{figure_ffi_element_type(type.element_type)}, 0]" if context == :structure

            case type.element_type.kind
              when :type_char_s
                ":string"
              else
                raise UnsupportedError, "FFI does not support arrays of unknown size, #{type.spelling}"
            end
          when :type_block_pointer
            # Objective-C block pointers (macOS) — treat as opaque pointer
            ":pointer"
          else
            raise UnsupportedError, "FFI has no type for #{type.spelling}"
        end
      end

      # Array elements in a struct are stored inline, so nested arrays stay
      # arrays and pointers to records stay pointers
      def figure_ffi_element_type(type)
        case type.canonical.kind
          when :type_constant_array
            figure_ffi_type(type.canonical, :structure)
          when :type_pointer
            type.canonical.pointee.canonical.kind == :type_record ? ":pointer" : figure_ffi_type(type)
          else
            figure_ffi_type(type)
        end
      end

      def figure_ffi_declared_type(type, context = nil)
        if type.declaration.spelling == "va_list"
          # va_list cannot be constructed from Ruby — functions with va_list
          # params are skipped in visit_function. Map to :pointer as fallback.
          ":pointer"
        elsif type.canonical.kind == :type_pointer && type.canonical.function?
          # Typedef'd function pointer (callback) — use the callback name
          ":#{type.declaration.ruby_name}"
        elsif type.canonical.kind == :type_function_proto
          ":pointer"
        elsif type.canonical.kind == :type_record
          figure_ffi_record_type(type, context)
        elsif type.canonical.kind == :type_enum
          figure_ffi_type(type.canonical, context)
        else
          spelling = type.declaration.spelling
          if ::FFI::TypeDefs.key?(spelling.to_sym)
            ":#{spelling}"
          else
            self.figure_ffi_type(type.canonical, context)
          end
        end
      end

      def figure_ffi_record_type(type, context = nil)
        if type.canonical.declaration.opaque_declaration?
          return ":pointer"
        end
        if type.anonymous?
          definer = type.declaration.anonymous_definer
          return definer ? definer.spelling.camelize : ":pointer"
        end

        case
          when context == :function
            "#{type.declaration.ruby_name}.by_value"
          when context == :callback
            "#{type.declaration.ruby_name}.by_value"
          else
            type.declaration.ruby_name
        end
      end

      def figure_ffi_pointer_type(type, context)
        case type.pointee.kind
          when :type_char_s
            case context
            when :callback_return
              ":pointer"
            else
              type.pointee.const_qualified? ? ":string" : ":pointer"
            end
          else
            figure_ffi_record_pointer_type(type.pointee, context) || ":pointer"
        end
      end

      def figure_ffi_record_pointer_type(type, context)
        return nil unless type.canonical.kind == :type_record
        return ":pointer" if type.canonical.declaration.opaque_declaration?
        return ":pointer" if @undefined_records.include?(type.canonical.declaration.usr)

        case context
          when :union, :structure, :typedef
            "#{type.canonical.declaration.ruby_name}.ptr"
          when :function, :callback, :callback_return
            "#{type.canonical.declaration.ruby_name}.by_ref"
          else
            type.canonical.declaration.ruby_name
        end
      end


      def add_indentation(content, indentation)
        content.lines.map do |line|
          if line.strip.empty?
            line
          else
            " " * indentation + line
          end
        end.join
      end

      # Render an enum with versioned constants as separate definitions per version threshold.
      def render_versioned_enum(cursor, versions)
        thresholds = versions.keys.compact.sort.reverse

        lines = []
        first = true
        thresholds.each do |threshold|
          guard = first ? "if" : "elsif"
          first = false
          lines << "#{guard} #{@version_check} >= #{threshold}"

          cumulative = (versions[nil] || []).dup
          versions.keys.compact.sort.each do |v|
            cumulative.concat(versions[v]) if v <= threshold
          end

          children = add_indentation(cumulative.map(&:rstrip).join(",\n"), 2)
          lines << add_indentation(render_cursor(cursor, "enum_decl", :children => children).strip, 2)
        end

        # else branch: unversioned constants only (may be empty, but enum must still be defined)
        base = versions[nil] || []
        lines << "else"
        children = add_indentation(base.map(&:rstrip).join(",\n"), 2)
        lines << add_indentation(render_cursor(cursor, "enum_decl", :children => children).strip, 2)
        lines << "end"
        lines.join("\n")
      end

      def render_cursor(cursor, template, local_variables = {})
        render_template(template, local_variables.merge(:cursor => cursor))
      end

      def render_callback(name, parameter_types, result_type)
        render_template("callback", :ruby => name, :parameter_types => parameter_types,
                        :result_type => result_type)
      end
    end
  end
end
