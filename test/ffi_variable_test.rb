# encoding: UTF-8

require 'rbconfig'
require 'tmpdir'

require_relative './abstract_test'
require 'ruby-bindgen/refinements/ffi_array_variables'

# Reads variables of a real library through the generated bindings. The library is
# Ruby itself, which exports its version.
class FfiVariableTest < AbstractTest
  VERSION = RUBY_VERSION.split(".").first(2).map(&:to_i)

  # The variable is the text, not a pointer to it
  def test_string
    assert_equal(RUBY_VERSION, load_bindings("extern const char ruby_version[];").RubyVersion.read_string)
  end

  def test_string_typedef
    assert_equal(RUBY_VERSION, load_bindings("typedef const char text[]; extern text ruby_version;").RubyVersion.read_string)
  end

  def test_array_of_unknown_length
    bindings = load_bindings("extern const int ruby_api_version[];")
    assert_equal(VERSION, bindings.RubyApiVersion.read_array_of_int(2))
  end

  def test_rows_of_unknown_length
    bindings = load_bindings("extern const int ruby_api_version[][3];")
    assert_equal(VERSION, bindings.RubyApiVersion.read_array_of_int(2))
  end

  def test_structs_of_unknown_length
    bindings = load_bindings("struct Part { int value; }; extern const struct Part ruby_api_version[];")
    assert_equal(VERSION, Array.new(2) { |index| bindings::Part.new(bindings.RubyApiVersion[index])[:value] })
  end

  # Only loads the bindings, the variable does not hold functions
  def test_functions
    ["[]", "[1]"].each do |size|
      bindings = load_bindings("typedef int (*callback)(int); extern callback ruby_api_version#{size};")
      assert_respond_to(bindings, :RubyApiVersion)
    end
  end

  def test_sized_string
    assert_equal(RUBY_VERSION, load_bindings("extern const char ruby_version[#{RUBY_VERSION.length + 1}];").RubyVersion.to_s)
  end

  def test_array
    assert_equal(VERSION, load_bindings("extern const int ruby_api_version[3];").RubyApiVersion.to_a.first(2))
  end

  def test_array_typedef
    assert_equal(VERSION, load_bindings("typedef int version[3]; extern const version ruby_api_version;").RubyApiVersion.to_a.first(2))
  end

  def test_array_of_structs
    bindings = load_bindings("struct Part { int value; }; extern const struct Part ruby_api_version[3];")
    assert_equal(VERSION, Array.new(2) { |index| bindings.RubyApiVersion[index][:value] })
  end

  def test_array_of_arrays
    assert_equal(VERSION, load_bindings("extern const int ruby_api_version[3][1];").RubyApiVersion.to_a.first(2))
  end

  def test_array_of_array_typedefs
    bindings = load_bindings("typedef int row[3]; extern const row ruby_api_version[1];")
    assert_equal(VERSION, bindings.RubyApiVersion.to_a.first(2))
  end

  private

  def load_bindings(source)
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "inline.h"), source)
      config = load_config(File.join(__dir__, "headers", "c"))
      config[:match] = ["inline.h"]
      config[:project] = "variables"
      config[:module] = "Bindings"

      outputter = RubyBindgen::TestOutputter.new(dir)
      generator = RubyBindgen::Generators::FFI.new(RubyBindgen::Inputter.new(dir, config[:match]), outputter, config)
      capture_io { generator.generate }

      bindings = Module.new
      bindings.extend(::FFI::Library)
      bindings.ffi_lib(::FFI::Platform.windows? ? RbConfig::CONFIG["LIBRUBY_SO"] : ::FFI::CURRENT_PROCESS)
      sandbox = Module.new
      sandbox.const_set(:Bindings, bindings)
      sandbox.module_eval(outputter.output_paths.find { |path, _| path.end_with?("inline.rb") }.last)
      bindings
    end
  end
end