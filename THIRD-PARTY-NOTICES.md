# Third-party notices

Lookout is released under the [MIT License](LICENSE). This page covers the third-party work it uses.

## Mac monitors

The standalone Mac package contains the disk and worker monitors, the menu bar app and the alert app. The monitors are built with Blood 0.0.23, so their binaries include parts of its runtime and standard library. The rest uses frameworks and tools supplied by macOS, which Lookout does not redistribute.

Include these files, copied unchanged from the Blood 0.0.23 release, with any package that contains the monitor binaries:

- [Blood license](licenses/blood/LICENSE) (MIT, Copyright (c) 2026 Anomaly)
- [Blood third-party notices](licenses/blood/THIRD-PARTY-NOTICES.md)
- [Unicode license](licenses/blood/UNICODE-LICENSE.txt)

Blood's notices cover its whole toolchain. Some entries describe components the monitors do not use. When the Blood version changes, replace all three files with the copies from that release.

## Investigation tools

The optional investigation tools are a separate Rust program, distributed as source only in the `investigation` folder of the Lookout repository. The Mac monitor package contains neither the program nor its Rust dependencies. Cargo downloads the dependencies when someone builds the tools, under each package's own license.

The program's `Cargo.lock` lists 65 third-party package versions. Of these, 61 declare MIT alone or as an option. The other four are:

| Package version | Declared license | In the Rust investigation executable for Mac |
| --- | --- | --- |
| `foldhash` 0.2.0 | Zlib | Yes |
| `unicode-normalization` 0.1.26 | (MIT OR Apache-2.0) AND Unicode-3.0 | Yes |
| `unicode-ident` 1.0.27 | (MIT OR Apache-2.0) AND Unicode-3.0 | No, lockfile only |
| `borsh-derive` 1.9.0 | Apache-2.0 | No, lockfile only |

The lockfile also has `r-efi` 7.2.0, which declares MIT OR Apache-2.0 OR LGPL-2.1-or-later. It is not in the Rust investigation executable for Mac.

### Before shipping the Rust investigation executable

1. From the `investigation` folder, list its dependencies with `cargo tree --locked -e normal --target aarch64-apple-darwin -f '{p} {l}'`. Repeat this for each target and after every lockfile change.
2. Review the license of each listed package version and bundle its copyright and license text.
3. Include the Unicode license files from `unicode-normalization` and from `regex-syntax`, at `src/unicode_tables/LICENSE-UNICODE`. The `regex-syntax` package metadata does not mention the second one.
4. Get the license text for `unicode-casefold` 0.2.0 from its upstream project. The published package has none.
5. Include the notices for the Rust standard library from the toolchain used for the build.
