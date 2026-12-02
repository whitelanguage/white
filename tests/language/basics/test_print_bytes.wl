// Test: PRINT_BYTES
// File: tests/language/basics/test_print_bytes.wl
// Focus: Byte prints as an unsigned integer, including aggregate and expanded arguments.

type Byte as Octet;
type Tag = Byte;

struct Bytes(first: Byte, last: UInt8)

func echo(value: Byte) -> Byte {
    return value;
}

func main() -> Int {
    let high: Byte = 255;
    let alias: Octet = 128;
    let named = Tag(high);
    let read = echo;

    print("scalar:", Byte(0), Byte(127), alias, named, read(high));

    let values: Vector(Byte) = [Byte(0), Byte(128), high];
    let fixed: Byte[3] = [Byte(0), Byte(128), high];
    let slice: Array(Byte) = values[0:3];
    print("vector:", values);
    print("array:", fixed);
    print("slice:", slice);
    print("pack:", values..., sep="|", end="!\n");
    print(Bytes(Byte(128), high));

    let text: Byte[3] = [Byte(111), Byte(107), Byte(0)];
    let ptr raw: Byte = ref text[0];
    print("text:", 'ÿ', raw, String(high));

    print("table:", end="");
    for (let i: Int = 0; i < 256; i++) {
        print(Byte(i), end=",");
    }

    print();
    print("PASS: unsigned Byte printing");

    return 0;
}
