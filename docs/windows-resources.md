# Windows resources

Pass a UTF-8 `.rc` file alongside the source when linking a Windows x64
executable or DLL with White's linker. `wlc` reads the script and writes the
resources into the PE image. A separate resource compiler is not needed.

```powershell
wlc app.wl app.rc --backend=machine --linker=white -o app.exe
```

For a DLL, add `--shared` and use a `.dll` output name. Resources are added
when the image is linked, so the script is not accepted with `-c`.

## Icons and manifests

A script can refer to an existing icon and manifest:

```rc
101 ICON "assets/app.ico"
1 24 "assets/app.manifest"
```

The first number is the resource ID. `ICON` expects an ICO file. Type `24`
is a manifest. Use ID `1` for an executable's application manifest. White
embeds the file as supplied. The Windows loader interprets the XML.

Paths are relative to the `.rc` file. For example, if the script above is
`win/app.rc`, the icon is read from `win/assets/app.ico` even when you run
`wlc` from the project root. Use forward slashes or doubled backslashes in
quoted paths.

Use `LANGUAGE primary, sublanguage` to set the language for the declarations
that follow. Without a `LANGUAGE` line, the default is neutral. Within one
image, the combination of type, name or ID, and language must be unique.

## File version

This is a complete `app.rc` that does not need any other files:

```rc
LANGUAGE 9, 1
1 VERSIONINFO
FILEVERSION 1,0,0,0
PRODUCTVERSION 1,0,0,0
BEGIN
    BLOCK "StringFileInfo"
    BEGIN
        BLOCK "040904b0"
        BEGIN
            VALUE "FileDescription", "White example"
            VALUE "ProductName", "Example"
            VALUE "FileVersion", "1.0.0.0"
        END
    END
    BLOCK "VarFileInfo"
    BEGIN
        VALUE "Translation", 0x0409, 1200
    END
END
```

`VERSIONINFO` uses resource ID `1`. `FILEVERSION` and `PRODUCTVERSION`
set the fixed numeric versions. The `FileVersion` string is set separately,
so change both if you want them to agree. In this example, `0409` is the
language ID for US English and `04b0` is the hexadecimal form of code page
`1200`. Keep the string-table key and the translation entry in sync.

The parser handles `ICON`, numeric manifest type `24`, and `VERSIONINFO`.
It does not run a preprocessor, expand macros from SDK headers, or handle
general resource types such as dialogs and menus. Use numeric constants
directly in the script.
