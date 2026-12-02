// tests/fixtures/linker/output_files.wl
import "file"


func collision(path: String) -> Bool {
    let opened = file.create_new(path)?;
    catch(err) { return err == file.Error.AlreadyExists; }

    opened.close();

    return false;
}

func main(argc: Int, ptr argv: String) -> Int {
    if (argc != 2) { return 1; }

    let old_path = argv[1] + "/reserved";
    let new_path = argv[1] + "/renamed";
    let first = file.create_new(old_path)?;
    catch(err) { return 2; }

    first.write("retained");
    if (first.last_error() != file.Error.None) { return 3; }

    first.close_checked()?;
    catch(err) { return 4; }

    if (!collision(old_path)) { return 5; }

    let existing = file.open(old_path)?;
    catch(err) { return 6; }

    let contents = existing.read_all()?;
    catch(err) { return 7; }

    existing.close();
    if (contents != "retained") { return 8; }

    let second = file.create_new(new_path)?;
    catch(err) { return 9; }

    second.close();
    file.rename(old_path, new_path)?;
    catch(err) { return 10; }

    if (file.exists(old_path)) { return 11; }

    let moved = file.open(new_path)?;
    catch(err) { return 12; }

    let replaced = moved.read_all()?;
    catch(err) { return 13; }

    moved.close();

    if (replaced != "retained") { return 14; }

    file.remove(new_path)?;
    catch(err) { return 15; }

    print("PASS: exclusive output files and replacement");

    return 0;
}
