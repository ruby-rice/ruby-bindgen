# encoding: UTF-8

require_relative './rice_test_base'

class TypeIndexTest < RiceAbstractTest
  def test_builds_typedef_and_qualified_name_lookups
    _parsed, collaborators = parse_cpp(<<~CPP)
      namespace Example {
        using MyInt = int;
        template<typename T> struct Box {};
      }
    CPP

    type_index = collaborators[:type_index]
    assert_equal "Example::Box", type_index.qualified_name_for("Box")
    assert_equal "MyInt", type_index.typedef_for("int").spelling
  end

  def test_leaves_out_inline_namespaces
    _parsed, collaborators = parse_cpp(<<~CPP)
      namespace Example {
        inline namespace v1 {
          using Count = unsigned int;
          namespace Detail { class Box {}; }
        }
        namespace v2 { class Other {}; }
      }
    CPP

    type_index = collaborators[:type_index]
    assert_equal "Example::Count", type_index.qualified_name_for("Count")
    assert_equal "Example::Detail::Box", type_index.qualified_name_for("Box")
    assert_equal "Example::v2::Other", type_index.qualified_name_for("Other")
  end
end
