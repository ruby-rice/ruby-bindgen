# encoding: UTF-8

require_relative './rice_test_base'

class NamerTest < RiceAbstractTest
  def test_rename_methods_matches_inline_namespace_collapsed_parent_type
    parsed, = parse_cpp(<<~CPP)
      namespace Outer {
        inline namespace guard_v1 {
          class Box {
          public:
            bool grab();
          };
        }
      }
    CPP

    cursor = find_cursor(parsed.translation_unit.cursor, :cursor_cxx_method, "grab")
    rename_methods = RubyBindgen::NameMapper.from_config([
      {"from" => "Outer::Box::grab", "to" => "grab"}
    ])
    namer = RubyBindgen::Namer.new(
      RubyBindgen::NameMapper.new,
      RubyBindgen::Generators::Rice::OPERATOR_MAPPINGS.merge(rename_methods),
      RubyBindgen::Generators::Rice::CONVERSION_TYPE_MAPPINGS
    )

    assert_equal "grab", namer.ruby(cursor)
  end

  def test_names_that_start_with_operator
    parsed, = parse_cpp(<<~CPP)
      struct S {
        int operatorCount();
        int operator_index(int position);
        bool operatorEnabled();
        S& operator,(int value);
      };
      void* operator new(decltype(sizeof(0)) size, S& pool);
      int operator""_km(unsigned long long value);
    CPP
    root = parsed.translation_unit.cursor
    namer = RubyBindgen::Namer.new

    { "operatorCount" => "operator_count",
      "operator_index" => "operator_index",
      "operatorEnabled" => "operator_enabled?" }.each do |spelling, name|
      assert_equal(name, namer.ruby(find_cursor(root, :cursor_cxx_method, spelling)))
    end

    operators = [find_cursor(root, :cursor_cxx_method, "operator,"),
                 find_cursor(root, :cursor_function, "operator new"),
                 find_cursor(root, :cursor_function, 'operator""_km')]
    operators.each { |cursor| assert_raises(RubyBindgen::UnsupportedError) { namer.ruby(cursor) } }
  end
end
