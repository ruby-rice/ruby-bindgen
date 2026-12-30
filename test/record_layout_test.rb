# encoding: UTF-8

require_relative './rice_test_base'

# Sources here lay out identically on MSVC and GCC/Clang, so the expected
# numbers hold on every platform
class RecordLayoutTest < RiceAbstractTest
  RecordLayout = RubyBindgen::Generators::FFI::RecordLayout

  def test_natural_layout_needs_nothing
    layout = layout_for("struct S { char a; double b; short c; };")

    assert_equal(:natural, layout.mode)
    assert_nil(layout.explicit_size)
    assert_equal(%w[a b c], layout.entries.map { |field| field.cursor.spelling })
  end

  def test_empty_struct_is_natural
    assert_equal(:natural, layout_for("struct S {};").mode)
  end

  def test_packed_without_tail_padding
    layout = layout_for("#pragma pack(push, 1)\nstruct S { char a; int b; };\n#pragma pack(pop)")

    assert_equal(:packed, layout.mode)
    assert_equal(1, layout.alignment)
    assert_nil(layout.explicit_size)
  end

  # FFI adds the padding itself
  def test_packed_with_tail_padding
    layout = layout_for("#pragma pack(push, 2)\nstruct S { int a; char b; };\n#pragma pack(pop)")

    assert_equal(:packed, layout.mode)
    assert_equal(2, layout.alignment)
    assert_nil(layout.explicit_size)
  end

  def test_bitfields_are_natural
    layout = layout_for("struct S { unsigned a : 3; unsigned : 4; char b; unsigned : 0; unsigned c : 1; };")

    assert_equal(:natural, layout.mode)
    assert_equal(["a", "", "b", "", "c"], layout.entries.map { |field| field.cursor.spelling })
  end

  def test_packed_bitfields
    layout = layout_for("#pragma pack(push, 1)\nstruct S { unsigned a : 20; unsigned b : 20; };\n#pragma pack(pop)")

    assert_equal(:packed, layout.mode)
    assert_nil(layout.explicit_size)
  end

  # libclang does not say where unnamed bitfields in anonymous members are
  def test_unnamed_bitfields_are_left_out_of_explicit_layouts
    layout = layout_for("struct S { union { int a; short b; }; unsigned c : 3; unsigned : 32; };")

    assert_equal(:explicit, layout.mode)
    assert_equal(%w[a b c], layout.entries.map { |field| field.cursor.spelling })
    assert_equal(12, layout.explicit_size)
  end

  def test_anonymous_members_are_flattened
    layout = layout_for("struct S { int a; union { int b; struct { short c; short d; }; }; int e; };")

    assert_equal(:explicit, layout.mode)
    assert_equal({ "a" => 0, "b" => 4, "c" => 4, "d" => 6, "e" => 8 },
                 layout.fields.to_h { |field| [field.cursor.spelling, field.byte_offset] })
  end

  # Only the newest version has the size libclang reports
  def test_older_versions_do_not_use_the_newest_size
    layout = layout_for("struct S { union { int a; short b; }; unsigned c : 3; unsigned : 32; };", { "c" => 2 })

    assert_equal([0, 0], layout.entries.map(&:byte_offset))
    assert_nil(layout.explicit_size)
    assert_equal(12, layout.explicit_size(version: 2))
  end

  def test_versions_reordered
    source = "struct S { union { int a; short x; }; int b; int c; };"

    refute(layout_for(source, { "c" => 2 }).versions_reordered?)
    assert(layout_for(source, { "b" => 2 }).versions_reordered?)
  end

  # The struct from clang-c/Index.h. GCC and Clang fill the gap after the two
  # chars, while MSVC starts a new unsigned int.
  def test_bitfield_placement_follows_the_target
    source = "struct S { unsigned a; unsigned char b; unsigned char c; unsigned d : 1; unsigned e : 1; const char *f; };"

    linux = layout_for(source, target: "x86_64-unknown-linux-gnu")
    assert_equal([6, 8], linux.fields.values_at(3, 5).map(&:byte_offset))

    windows = layout_for(source, target: "x86_64-pc-windows-msvc")
    assert_equal([8, 16], windows.fields.values_at(3, 5).map(&:byte_offset))
    assert_equal([:natural, :natural], [linux.mode, windows.mode])
  end

  private

  def layout_for(source, versions = {}, target: nil)
    parsed, = parse_cpp(source, extra_args: target ? ["--target=#{target}"] : [])
    record = find_cursor(parsed.translation_unit.cursor, :cursor_struct, "S")
    RecordLayout.new(record) { |field| versions[field.spelling] }
  end
end
