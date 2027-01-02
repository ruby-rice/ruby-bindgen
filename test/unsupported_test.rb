# encoding: UTF-8

require 'open3'
require 'tmpdir'
require 'yaml'

require_relative './abstract_test'

# A declaration that ruby-bindgen cannot write bindings for stops the run. The
# error has to say which one it is, and skipping what it names has to work.
class UnsupportedTest < AbstractTest
  HEADERS = File.join(__dir__, "headers")

  def test_ffi_complex
    assert_unsupported("h", "double _Complex bad(int a);", "bad", /_Complex/)
  end

  def test_ffi_int128
    # Not available on every target
    assert_unsupported("h", "__int128 bad(int a);", "bad", /__int128/, clang_args: ["--target=x86_64-unknown-linux-gnu"])
  end

  def test_ffi_parameter
    assert_unsupported("h", "int bad(float _Complex a);", "bad", /_Complex/)
  end

  # Functions that use a skipped type are left out too, so one entry is enough
  def test_ffi_typedef
    assert_unsupported("h", <<~C, "vec4", /__attribute__/)
      typedef float vec4 __attribute__((vector_size(16)));
      vec4 bad(vec4 a);
    C
  end

  def test_ffi_typedef_struct
    assert_unsupported("h", "typedef struct { int n; float _Complex c; } Bad;", "Bad", /_Complex/)
  end

  # The anonymous struct has no name to skip, so the error is about the outer one
  def test_ffi_anonymous_member
    assert_unsupported("h", "struct Bad { int n; struct { float _Complex c; } inner; };", "Bad", /_Complex/)
  end

  # Nothing here can be skipped by name, so the error suggests skipping the header
  def test_ffi_unnamed
    error = assert_raises(RubyBindgen::UnsupportedError) { generate("h", "\nstruct { int n; float _Complex c; } table;") }
    assert_match(/fixture\.h:2: .*unnamed.*_Complex/, error.message.lines.first)

    skip = YAML.safe_load(error.message[/^skip:\n.*\n/]).fetch("skip")
    Dir.mktmpdir do |dir|
      %w[fixture.h other.h].each { |name| FileUtils.touch(File.join(dir, name)) }
      assert_equal(["other.h"], RubyBindgen::Inputter.new(dir, ["*.h"], skip).map { |_, relative_path| relative_path })
    end
  end

  def test_ffi_variable
    assert_unsupported("h", "extern int bad[0];", "bad", /int\[0\]/)
  end

  def test_ffi_line_number
    assert_unsupported("h", <<~C, "bad", /_Complex/, line: 2)
      #pragma once
      double _Complex bad(int a);
    C
  end

  # Looking for the va_list stops early, which must not hide the next error
  def test_ffi_after_va_list
    assert_unsupported("h", <<~C, "bad", /_Complex/, line: 3)
      #include <stdarg.h>
      int log_values(const char* format, va_list values);
      double _Complex bad(int a);
    C
  end

  def test_rice_operators
    { "bool operator<=>(const S& other) const;" => "operator<=>",
      "S& operator,(int value);" => "operator,",
      "void* operator new(decltype(sizeof(0)) size);" => "operator new",
      "void operator delete(void* pointer);" => "operator delete" }.each do |declaration, name|
      assert_unsupported("hpp", "namespace N { struct S {\n#{declaration} }; }", "N::S::#{name}", /#{Regexp.escape(name)}/,
                         line: 2, clang_args: ["-std=c++20"])
    end
  end

  # Looking for the index parameter stops early, which must not hide the next error
  def test_rice_after_index_operator
    assert_unsupported("hpp", <<~CPP, "List::operator,", /operator,/, line: 3)
      struct List {
        int& operator[](int index);
        List& operator,(int value);
      };
    CPP
  end

  def test_rice_operator_in_template
    assert_unsupported("hpp", <<~CPP, "Box::operator,", /operator,/, line: 2)
      template<typename T> struct Box {
        Box& operator,(int value);
      };
      typedef Box<int> IntBox;
    CPP
  end

  # An operator can be given a name instead of being skipped
  def test_rice_rename_operator
    source = "struct S { bool operator<=>(const S& other) const; };"
    config = { clang_args: ["-std=c++20"], symbols: { rename_methods: [{ "from" => "operator<=>", "to" => "compare" }] } }
    assert_includes(generate("hpp", source, **config), '"compare"')
  end

  # What the command prints: no backtrace, because this is not a bug
  def test_command
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "fixture.h"), "double _Complex bad(int a);\nint good(int a);\n")
      config = { "input" => dir, "output" => dir, "format" => "FFI", "project" => "sample" }
      config["libclang"] = ENV["LIBCLANG"] if ENV["LIBCLANG"]
      path = File.join(dir, "bindings.yaml")
      File.write(path, config.to_yaml)

      _, errors, status = run_command(path)
      refute(status.success?)
      assert_match(/\AError: .*fixture\.h:1: /, errors)
      refute_match(/\.rb:\d+/, errors)

      # The error contains the YAML that fixes it
      File.write(path, config.to_yaml + suggested_config(errors))
      _, errors, status = run_command(path)
      assert(status.success?, errors)
      assert_includes(File.read(File.join(dir, "fixture.rb")), "attach_function :good")
    end
  end

  private

  GOOD = { "h" => "int good(int a);", "hpp" => "struct Good { int value; };" }.freeze

  def assert_unsupported(extension, source, name, reason, line: 1, **overrides)
    error = assert_raises(RubyBindgen::UnsupportedError) { generate(extension, source, **overrides) }
    summary = error.message.lines.first
    assert_match(/fixture\.#{extension}:#{line}: /, summary)
    assert_includes(summary, name)
    assert_match(reason, summary)

    # Skip exactly what the error says to
    symbols = YAML.safe_load(suggested_config(error.message)).fetch("symbols")
    assert_equal([name], symbols["skip"])
    result = generate(extension, source, **overrides, symbols: { skip: symbols["skip"] })
    assert_match(/good/i, result)
    refute_match(/\bbad\b/i, result)
  end

  def suggested_config(message)
    message[/^symbols:\n(?:[ ]+.*(?:\n|\z))+/] or flunk("No configuration in: #{message}")
  end

  def generate(extension, source, clang_args: [], **overrides)
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "fixture.#{extension}"), "#{source}\n#{GOOD[extension]}\n")
      config = load_config(File.join(HEADERS, extension == "h" ? "c" : "cpp"))
      config[:match] = ["fixture.#{extension}"]
      config[:project] = "sample"
      config[:clang_args] = (config[:clang_args] || []) + clang_args
      config[:symbols] = {}
      overrides.each { |key, value| config[key] = value }

      outputter = RubyBindgen::TestOutputter.new(dir)
      klass = extension == "h" ? RubyBindgen::Generators::FFI : RubyBindgen::Generators::Rice
      capture_io { klass.new(RubyBindgen::Inputter.new(dir, config[:match]), outputter, config).generate }
      outputter.output_paths.values.join("\n")
    end
  end

  def run_command(config_path)
    root = File.expand_path("..", __dir__)
    Open3.capture3(RbConfig.ruby, "-I#{root}/lib", "#{root}/bin/ruby-bindgen", config_path, chdir: root)
  end
end
