// Test: IMPORT_TYPE_INFERENCE
// File: tests/language/modules/test_import_type_inference.wl
// Focus: Infer concrete constructors and enum members from the visible type names.

import * from "../../fixtures/modules/auto_type_provider.wl"
import ImportedRecord as RecordAlias, ImportedMode as ModeAlias from "../../fixtures/modules/auto_type_provider.wl"


func main() -> Int {
    let record = ImportedRecord(41);
    let renamed = RecordAlias(42);
    let ready = ImportedMode.Ready;
    let waiting = ModeAlias.Waiting;

    if (record.value != 41 || renamed.value != 42 || ready != ModeAlias.Ready ||
        waiting != ImportedMode.Waiting) {
        print("FAIL: imported type inference");
        return 1;
    }

    print("PASS: imported type inference");
    return 0;
}
