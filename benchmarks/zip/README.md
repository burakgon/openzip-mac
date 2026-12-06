# ZIP, against the others

The numbers on [the website](https://burakgon.github.io/openzip-mac/#numbers) and in the
[README](../../README.md#zip-on-every-core) come from here. Run it on your own Mac:

    benchmarks/zip/run.sh FOLDER PROGRAM [HELPERS]

- **FOLDER**: many small files. Ours is a node_modules folder: 12,146 files, 234 MB.
- **PROGRAM**: one large file. Ours is Xcode's `swift-frontend`, 174 MB.
- A third set is made on the spot: 32 files of 8 MiB of random bytes, which do not compress.
- **HELPERS**: the Helpers folder of the OpenZip that races,
  `/Applications/OpenZip.app/Contents/Helpers` unless you name another.

Every tool makes a ZIP of each set, and extracts the same ZIP of it: the one `zip` made.
Each case runs once to warm up, and that run is checked. The ZIP must test clean with
`unzip -t` and hold every file, and what comes out must match the original byte for byte.
Then five runs; the median counts. The time is the wall-clock time of the whole command,
starting the program included.

| | Makes | Extracts |
| --- | --- | --- |
| OpenZip | `ozip a -mx=6`, as the app runs it at Normal | `ozip x` |
| ditto | `ditto -c -k --sequesterRsrc --keepParent`, which Apple's manual says makes a ZIP "similarly to the Finder's Compress" | `ditto -x -k` |
| zip, unzip | `zip -r` | `unzip` |
| bsdtar | `tar --format zip -c` | `tar -x` |
| 7-Zip | `7zz a -tzip -mx=5`, its Normal | `7zz x` |

Each tool works at the level it uses when nobody changes it. ditto, zip, unzip and bsdtar are
the ones macOS ships; 7-Zip is the copy inside OpenZip, built from 7-Zip's own source.

[`results/mac-mini-m4.json`](results/mac-mini-m4.json) holds every run the website shows:
a Mac mini with an Apple M4 and 16 GB, macOS 27.2.1, on 6 December 2026.
