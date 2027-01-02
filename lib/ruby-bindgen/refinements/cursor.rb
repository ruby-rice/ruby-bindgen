module FFI
  module Clang
    class Cursor
      def self.namer
        @namer || raise("Namer not set — generator must call Cursor.namer= before processing")
      end

      def self.namer=(value)
        @namer = value
      end

      # Call the block after libclang has returned instead of from its callback.
      # Leaving a callback early, with break or methods such as any? and first,
      # makes FFI lose an exception raised later by an outer block. The iteration
      # then just ended, so declarations went missing without an error.
      def each(recurse = true, &block)
        return to_enum(:each, recurse) unless block_given?

        pending = children_with_parents.reverse
        until pending.empty?
          child, parent = pending.pop
          result = block.call(child, parent)
          break if result == :break

          if result == :recurse || (recurse && result != :continue)
            pending.concat(child.children_with_parents.reverse)
          end
        end
      end

      def ruby_name
        self.class.namer.ruby(self)
      end

      def cruby_name
        self.class.namer.cruby(self)
      end

      # The qualified name without inline namespaces, which C++ allows to leave
      # out. They are usually versions that code should not mention:
      # std::size_t instead of libc++'s std::__1::size_t.
      def public_qualified_name
        names = []
        cursor = self
        until cursor.kind == :cursor_translation_unit
          raise ArgumentError, "Invalid semantic parent: #{self}" if cursor.kind == :cursor_invalid_file

          hidden = cursor.kind == :cursor_linkage_spec ||
                   (cursor.kind == :cursor_namespace && cursor.inline_namespace?)
          names.unshift(cursor.spelling) unless hidden
          cursor = cursor.semantic_parent
        end
        names.join("::")
      end

      # Direct children in source order, each with the parent libclang reports
      protected def children_with_parents
        result = []
        collect = proc do |child, parent, _|
          result << [Cursor.new(child, @translation_unit), Cursor.new(parent, @translation_unit)]
          :continue
        end
        Lib.visit_children(@cursor, collect, nil)
        result
      end

      def anonymous_definer
        return nil unless self.anonymous?

        if self.kind == :cursor_namespace
          return self
        end

        # This could be a typedef of a field declaration in union or struct
        #
        # typedef struct {
        #   union {
        #     char *sdata;
        #     int idata;
        #   } u;
        # } F_TextItemT;
        _, result = self.translation_unit.cursor.find do |child, parent|
          self.eql?(child) && (parent.kind == :cursor_field_decl ||
                               parent.kind == :cursor_typedef_decl)
        end

        # Or this could be a variable declaration
        #
        # struct {
        #   int Value;
        #   uint8_t String[4];
        # } MyArray_t;
        unless result
          variables = self.translation_unit.cursor.find_by_kind(true, :cursor_variable)
          result = variables.find do |variable|
            self.eql?(variable.type.declaration)
          end
        end
        result
      end

    end
  end
end
