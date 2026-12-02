// Test: NARROW_CONSTANTS
// File: tests/language/types/test_narrow_constants.wl
// Focus: Narrow signed constants compare like the same values loaded from memory or fallible results.

func narrow() -> Int8? { return -7; }
func short_value() -> Int16? { return -30000; }

func check_i8(value: Int8) -> Bool {
    return value == Int8(-7) && Int8(-7) == value &&
           !(value != Int8(-7)) && !(Int8(-7) != value) &&
           value < Int8(-6) && value <= Int8(-7) &&
           value > Int8(-8) && value >= Int8(-7) &&
           Int8(-8) < value && Int8(-7) <= value &&
           Int8(-6) > value && Int8(-7) >= value;
}

func check_i16(value: Int16) -> Bool {
    return value == Int16(-30000) && Int16(-30000) == value &&
           !(value != Int16(-30000)) && !(Int16(-30000) != value) &&
           value < Int16(-29999) && value <= Int16(-30000) &&
           value > Int16(-30001) && value >= Int16(-30000);
}

func check_limits(small: Int8, short: Int16, byte: Byte, unsigned: UInt16) -> Bool {
    return small == Int8(-128) && small < Int8(-127) &&
           short == Int16(-32768) && short < Int16(-32767) &&
           byte == Byte(255) && byte > Byte(254) &&
           unsigned == UInt16(65535) && unsigned > UInt16(65534);
}

func main() -> Int {
    let value = narrow()?;
    catch(err) { return 1; }

    let short = short_value()?;
    catch(err) { return 2; }

    if (!check_i8(value) || !check_i16(short)) { return 3; }

    let bytes: Vector(Int8) = [Int8(-7), Int8(-128)];
    let shorts: Vector(Int16) = [Int16(-30000), Int16(-32768)];
    if (!check_i8(bytes[0]) || !check_i16(shorts[0]) ||
        !check_limits(bytes[1], shorts[1], Byte(255), UInt16(65535))) { return 4; }
    if (value != Int8(-7) || short != Int16(-30000)) { return 5; }

    print("PASS: narrow signed and unsigned constants");

    return 0;
}
