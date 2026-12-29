// Struct layouts that FFI's default rules get wrong unless told otherwise.
// Only use types and bitfield groupings here that MSVC and GCC/Clang lay out
// identically, because the expected output is shared by every platform.
// Platform-dependent layouts are covered by inline sources in ffi_layout_test.rb.

enum LayoutColor { LAYOUT_RED, LAYOUT_GREEN };

// --- Natural layout: must not gain any explicit layout information ---

struct NaturalLayout {
  char tag;
  double value;
  enum LayoutColor color;
};

struct EmbeddedEnum {
  enum EmbeddedKind { KIND_A, KIND_B } kind;
  int value;
};

// --- Packing ---

#pragma pack(push, 1)
struct PackedOne {
  char tag;
  int value;
  double weight;
};
#pragma pack(pop)

#pragma pack(push, 2)
struct PackedTwo {
  int value;
  char tag;
};
#pragma pack(pop)

struct HoldsPacked {
  char tag;
  struct PackedOne packed;
  int after;
};

// --- Bitfields ---

struct Bitfields {
  unsigned int first : 3;
  unsigned int second : 5;
  int negative : 4;
  int after;
};

// A zero-width bitfield starts a new storage unit
struct BitfieldGroups {
  unsigned int low : 20;
  unsigned int : 0;
  unsigned int high : 32;
  unsigned int : 4;
  unsigned int last : 1;
};

// Bitfield names that already mean something on FFI::Struct
struct BitfieldNames {
  unsigned int size : 4;
  unsigned int end : 4;
};

union BitfieldUnion {
  unsigned int raw;
  unsigned int low : 8;
};

// --- Anonymous members ---

struct AnonymousMembers {
  int kind;
  union {
    int number;
    double real;
    struct {
      short x;
      short y;
    };
    void (*callback)(int code);
  };
  int after;
};
