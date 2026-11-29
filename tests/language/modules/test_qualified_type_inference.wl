// Test: QUALIFIED_TYPE_INFERENCE
// File: tests/language/modules/test_qualified_type_inference.wl
// Focus: Infer concrete record and class types from namespace-qualified constructors.

import "../../fixtures/modules/auto_type_provider.wl" as provider
import "strings"


func main() -> Int {
    let record = provider.ImportedRecord(41);
    let box = provider.ImportedBox(42);
    let output = strings.Builder(8);
    output.write("qualified constructor")?;
    catch(err) { return 1; }

    let text: String = output.build()?;
    catch(err) { return 1; }

    if (record.value != 41 || box.value != 42 || text != "qualified constructor") {
        print("FAIL: qualified constructor inference");
        return 1;
    }

    print("PASS: qualified constructor inference");
    return 0;
}
