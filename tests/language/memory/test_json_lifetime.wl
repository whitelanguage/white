// Test: JSON_LIFETIME
// File: tests/language/memory/test_json_lifetime.wl
// Focus: Releasing JSON arrays, their Value elements, and encoder output across repeated construction.

import "json"

func main() -> Int {
    for (let round: Int = 0; round < 10; round++) {
        let value: json.Value = json.array();
        for (let i: Int = 0; i < 10000; i++) {
            value.append(json.integer(Long(i))?)?;
            catch(err) {
                print("FAIL: JSON value construction");
                return 1;
            }
        }

        let encoded: String = json.encode(value)?;
        catch(err) {
            print("FAIL: JSON encoding");
            return 1;
        }

        if (encoded.length() == 0 || encoded[0] != Byte('[')) {
            print("FAIL: JSON encoder output");
            return 1;
        }

        // the iteration scope drops both the array graph and its encoded bytes
    }

    print("PASS: JSON value lifetime");
    return 0;
}
