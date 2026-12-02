// tests/fixtures/modules/auto_type_provider.wl

struct ImportedRecord(value: Int)

enum ImportedMode {
    Waiting,
    Ready,
}

class ImportedBox {
    let value: Int;

    init(value: Int) {
        self.value = value;
    }
}
