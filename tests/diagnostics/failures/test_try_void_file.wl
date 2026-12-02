// Test: TRY_VOID_FILE
// File: tests/diagnostics/failures/test_try_void_file.wl
// Focus: Reject File.write with '?' after earlier fallible calls and owned locals.
// Expected Error: "TypeError: Cannot use '?' on a non-fallible value of type Void."

import "file"


func main() -> Int {
    let output = file.create("unused.tmp")?;
    catch(err) { return 1; }

    output.write("text")?;
    catch(err) { return 2; }

    output.close_checked()?;
    catch(err) { return 3; }

    return 0;
}
