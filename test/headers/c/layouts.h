// Struct layouts that FFI's default rules get wrong unless told otherwise.

enum LayoutColor { LAYOUT_RED, LAYOUT_GREEN };

// --- Natural layout: must not gain any explicit layout information ---

struct NaturalLayout {
  char tag;
  double value;
  enum LayoutColor color;
  int grid[2][3];
};

struct ArrayMembers {
  char tag;
  struct NaturalLayout *pointers[2];
  struct NaturalLayout values[2];
  enum LayoutColor colors[3];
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

// MSVC does not put bitfields of different types together, but FFI takes care of
// that
struct PlatformBitfields {
  char tag;
  unsigned int flag : 1;
  long count;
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

// --- Flexible array members ---

struct FlexibleArray {
  char count;
  int values[];
};

struct FlexibleText {
  int length;
  char text[];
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

// Has explicit offsets, which depend on the platform because long does
struct PlatformMembers {
  char tag;
  union {
    int number;
    char letter;
  };
  long count;
  unsigned int flag : 1;
};
