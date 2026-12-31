# encoding: UTF-8

require 'open3'
require 'rbconfig'

require_relative './abstract_test'
require 'ruby-bindgen/refinements/ffi_array_variables'

# Attaches variables that Ruby's own library exports
class FfiArrayVariablesTest < AbstractTest
  VERSION = RUBY_VERSION.split(".").first(2).map(&:to_i)

  class Part < ::FFI::Struct
    layout :value, :int
  end

  def setup
    @library = Module.new
    @library.extend(::FFI::Library)
    @library.ffi_lib(::FFI::Platform.windows? ? RbConfig::CONFIG["LIBRUBY_SO"] : ::FFI::CURRENT_PROCESS)
  end

  def test_array
    @library.attach_variable(:version, :ruby_api_version, [:int, 3])
    assert_equal(VERSION, @library.version.to_a.first(2))
    assert_equal(3, @library.version.size)
  end

  def test_array_of_structs
    @library.attach_variable(:version, :ruby_api_version, [Part, 3])
    assert_equal(VERSION, Array.new(2) { |index| @library.version[index][:value] })
  end

  def test_text
    @library.attach_variable(:version, :ruby_version, [:char, RUBY_VERSION.length + 1])
    assert_equal(RUBY_VERSION, @library.version.to_s)
  end

  def test_text_of_unknown_length
    @library.attach_variable(:description, :ruby_description, [:char])
    assert_equal(RUBY_DESCRIPTION[/\Aruby \S+/], @library.description.read_string[/\Aruby \S+/])
  end

  def test_array_of_unknown_length
    @library.attach_variable(:version, :ruby_api_version, [:int])
    assert_equal(VERSION, @library.version.read_array_of_int(2))
    assert_equal(VERSION.last, @library.version[1].read_int)
  end

  def test_structs_of_unknown_length
    @library.attach_variable(:version, :ruby_api_version, [Part])
    assert_equal(VERSION, Array.new(2) { |index| Part.new(@library.version[index])[:value] })
  end

  def test_rows_of_unknown_length
    @library.attach_variable(:version, :ruby_api_version, [[:int, 1]])
    assert_equal(VERSION.last, @library.version[1].read_int)
  end

  def test_library_types
    @library.typedef(:int, :number)
    @library.attach_variable(:known, :ruby_api_version, [:number, 3])
    @library.attach_variable(:unknown, :ruby_api_version, [:number])
    assert_equal(VERSION, @library.known.to_a.first(2))
    assert_equal(VERSION.last, @library.unknown[1].read_int)
  end

  def test_same_name
    @library.attach_variable(:ruby_version, [:char])
    assert_equal(RUBY_VERSION, @library.ruby_version.read_string)
  end

  def test_other_types
    @library.attach_variable(:major, :ruby_api_version, :int)
    @library.attach_variable(:part, :ruby_api_version, Part)
    assert_equal(VERSION.first, @library.major)
    assert_equal(VERSION.first, @library.part[:value])
  end

  def test_returns_address
    known = @library.attach_variable(:known, :ruby_api_version, [:int, 3])
    unknown = @library.attach_variable(:unknown, :ruby_api_version, [:int])
    assert_equal(known.address, unknown.address)
    assert_equal(known.address, @library.unknown.address)
  end

  def test_attached_variables
    @library.attach_variable(:major, :ruby_api_version, :int)
    @library.attach_variable(:version, :ruby_version, [:char])
    assert_equal({ major: ::FFI::Type::INT, version: ::FFI::Type::POINTER }, @library.attached_variables)
  end

  def test_missing
    [[:int], [:int, 3]].each do |type|
      assert_raises(::FFI::NotFoundError) { @library.attach_variable(:missing, :no_such_variable, type) }
    end
  end

  # Bindings ship with this file, so it cannot depend on ruby-bindgen
  def test_works_without_ruby_bindgen
    script = <<~RUBY
      require ARGV[0]
      library = Module.new { extend FFI::Library }
      library.ffi_lib(FFI::Platform.windows? ? RbConfig::CONFIG["LIBRUBY_SO"] : FFI::CURRENT_PROCESS)
      library.attach_variable(:version, :ruby_version, [:char])
      print library.version.read_string, defined?(RubyBindgen::Generators).inspect
    RUBY
    file = File.expand_path("bindings/c/ffi_array_variables.rb", __dir__)
    output, status = Open3.capture2e(RbConfig.ruby, "-e", script, file)
    assert(status.success?, output)
    assert_equal("#{RUBY_VERSION}nil", output)
  end
end
