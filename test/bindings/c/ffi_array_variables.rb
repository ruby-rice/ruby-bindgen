# Array support for attach_variable, with the syntax struct fields use for arrays:
#
#   attach_variable :values, [:int, 3]
#
#   MyLibrary.values.to_a
#
# Leave out the length if it is not known, as in extern const char name[]. The
# variable is then a pointer to the first element:
#
#   attach_variable :name, [:char]
#
#   MyLibrary.name.read_string
#
# This extends FFI and does not depend on ruby-bindgen, which copies it next to
# the bindings that need it.

require 'ffi'

unless FFI::Library.const_defined?(:ArrayVariables)
  module FFI
    module Library
      module ArrayVariables
        def attach_variable(mname, a1, a2 = nil)
          cname, type = a2 ? [a1, a2] : [mname.to_s, a1]
          return super unless type.is_a?(::Array)

          element_type, length = type
          if length
            super(mname, cname, find_array_type(type))
          else
            attach_array_pointer(mname, cname, find_array_type(element_type))
          end
        end

        def attached_variables
          pointers = defined?(@ffi_garrays) ? @ffi_garrays : {}
          super.merge(pointers.transform_values { Type::POINTER })
        end

        private

        # Arrays hold structs themselves, not pointers to them
        def find_array_type(type)
          if type.is_a?(::Array)
            Type::Array.new(find_array_type(type[0]), type[1])
          elsif type.is_a?(Class) && type < Struct
            Type::Struct.new(type)
          else
            find_type(type)
          end
        end

        def attach_array_pointer(mname, cname, element_type)
          address = find_variable_address(cname)
          @ffi_garrays = {} unless defined?(@ffi_garrays)
          @ffi_garrays[mname.to_sym] = Pointer.new(element_type, address)
          module_eval(<<-CODE, __FILE__, __LINE__ + 1)
            def self.#{mname}
              @ffi_garrays[#{mname.to_sym.inspect}]
            end
          CODE
          address
        end

        def find_variable_address(cname)
          ffi_libraries.each do |library|
            address = library.find_variable(cname.to_s)
            return address unless address.nil? || address.null?
          rescue LoadError
            # Try the next library
          end
          raise NotFoundError.new(cname, ffi_libraries)
        end
      end
      prepend ArrayVariables
    end
  end
end
