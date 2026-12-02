// src/linker/output.wl
import "file"
import "process"
import "sys"


extern func chmod(path: AnyPtr, mode: UInt32) -> Int from "C";

struct LinkOutput(path: String, bytes: Vector(Byte), executable: Bool = false, staged: String = "", backup: String = "", saved: Bool = false, installed: Bool = false)

func link_output_file(path: String, role: String) -> Optional(file.File) {
// create temp sibling on the same filesystem with O_EXCL to avoid cross-device copies or races
    let prefix = path + ".wlc-" + process.id() + "-";
    for (let attempt = 0; attempt < 64; attempt++) {
        let candidate = prefix + attempt + role;
        let opened = file.create_new(candidate)?;
        catch(err) {
            if (err == file.Error.AlreadyExists) { continue; }
            print("LinkError: Could not create temporary output '" + candidate + "' (", err, ").", sep="");

            return null;
        }

        return opened;
    }

    print("LinkError: Could not reserve temporary output beside '" + path + "'.");
    return null;
}

func remove_link_file(path: String) -> Void {
    if (path.length() == 0) { return; }

    file.remove(path)?;
    catch(err) {
        print("Warning: Could not remove linker temporary file '" + path + "' (", err, ").", sep="");
    }
}

func prepare_link_output(ref output: LinkOutput) -> Bool {
// flush and close both outputs before renaming either file in a DLL + .lib pair
    let opened = link_output_file(output.path, ".tmp");
    if (opened is null) { return false; }

    let target: file.File = opened;
    output.staged = target.path;
    target.write_bytes(output.bytes)?;
    catch(err) {
        target.close();
        print("LinkError: Could not write output for '" + output.path + "' (", err, ").", sep="");

        return false;
    }

    target.close_checked()?;
    catch(err) {
        print("LinkError: Could not close output for '" + output.path + "' (", err, ").", sep="");
        return false;
    }

    // roll back if chmod fails so the existing executable stays intact.
    if (sys.OS == sys.Os.Linux) {
        if (output.executable) {
            let name: Vector(Byte) = [];
            for (let byte = 0; byte < output.staged.length(); byte++) {
                name.append(output.staged[byte]);
            }

            name.append(Byte(0));
            if (chmod(AnyPtr(ref name[0]), 493U) != 0) {
                print("LinkError: Could not set executable permissions for '" + output.path + "'.");
                return false;
            }
        }
    }

    // probe destination writability without truncating before displacing the old file.
    let previous = file.File(output.path, "rb+");
    if (!previous.is_open()) {
        if (previous.last_error() == file.Error.NotFound) { return true; }

        print("LinkError: Could not replace '" + output.path + "' (", previous.last_error(), ").", sep="");

        return false;
    }

    previous.close_checked()?;
    catch(err) {
        print("LinkError: Could not close existing output '" + output.path + "'.");
        return false;
    }

    let reserved = link_output_file(output.path, ".bak");
    if (reserved is null) { return false; }

    let backup: file.File = reserved;
    output.backup = backup.path;
    backup.close_checked()?;
    catch(err) {
        print("LinkError: Could not close output backup '" + output.backup + "'.");
        return false;
    }

    return true;
}

func restore_link_outputs(outputs: Vector(LinkOutput)) -> Void {
// best-effort rollback on failure; never unlink the only remaining good output
    for (let i = outputs.length() - 1; i >= 0; i--) {
        let output = outputs[i];
        if (output.saved) {
            file.rename(output.backup, output.path)?;
            catch(err) {
                print("LinkError: Could not restore '" + output.path + "', its previous contents remain at '" + output.backup + "'.");
                remove_link_file(output.staged);
                continue;
            }
        } else if (output.installed) {
            file.remove(output.path)?;
            catch(err) {
                print("LinkError: Could not remove incomplete output '" + output.path + "'.");
            }
        }

        if (!output.saved) { remove_link_file(output.backup); }

        remove_link_file(output.staged);
    }
}

func write_link_outputs(outputs: Vector(LinkOutput)) -> Bool {
// atomically replace a paired DLL and import library with rollback on write/rename error
    for (let prepare = 0; prepare < outputs.length(); prepare++) {
        let output = outputs[prepare];
        let prepared = prepare_link_output(ref output);
        outputs[prepare] = output;
        if (!prepared) {
            restore_link_outputs(outputs);
            return false;
        }
    }

    for (let install = 0; install < outputs.length(); install++) {
        let output = outputs[install];
        if (output.backup.length() != 0) {
            file.rename(output.path, output.backup)?;
            catch(err) {
                print("LinkError: Could not save existing output '" + output.path + "' (", err, ").", sep="");
                restore_link_outputs(outputs);

                return false;
            }

            output.saved = true;
            outputs[install] = output;
        }

        file.rename(output.staged, output.path)?;
        catch(err) {
            print("LinkError: Could not install output '" + output.path + "' (", err, ").", sep="");
            restore_link_outputs(outputs);

            return false;
        }

        output.staged = "";
        output.installed = true;
        outputs[install] = output;
    }

    for (let cleanup = 0; cleanup < outputs.length(); cleanup++) {
        remove_link_file(outputs[cleanup].backup);
    }

    return true;
}

func write_link_output(path: String, bytes: Vector(Byte), executable: Bool = false) -> Bool {
    return write_link_outputs([LinkOutput(path, bytes, executable)]);
}
