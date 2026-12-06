# Changelog

Notable changes to OpenZip, newest first. Versions follow [semantic versioning](https://semver.org).

## 1.2.1

The same app as 1.2.0, under a new license.

- **OpenZip is now under the GNU GPL 3.0.** Anyone may use it, change it and share it. Whoever shares OpenZip, or a program made from it, has to share it under the same license, with its source.
- Settings → About links to the license.

## 1.2.0

ZIP archives are made, extracted and tested on every core at once.

- **ZIP on every core.** OpenZip has a helper of its own for ZIP archives. It cuts every file into parts of a megabyte and compresses them all at the same time, the way pigz and Bun do, so even a single large file uses every core. Extracting and testing take on every file of the archive at once. On a machine with 24 cores, against 7-Zip, which did all of this before:

  | | Creating | Extracting | Testing |
  | --- | --- | --- | --- |
  | 11,000 small files, 144 MB | 1.09 s → 0.17 s | 0.56 s → 0.15 s | 0.36 s → 0.07 s |
  | one program of 212 MB | 11.9 s → 0.28 s | 0.66 s → 0.50 s | 0.62 s → 0.49 s |
  | 256 MB that does not compress | 0.34 s → 0.10 s | 0.09 s → 0.02 s | 0.07 s → 0.01 s |

- **What does not shrink is not compressed.** Photos, videos and archives inside an archive are recognized from a few samples and stored as they are, instead of costing the full time of compressing them.
- **The same archives as before.** Names, permissions, times, links and the fields Windows reads are written exactly as 7-Zip writes them, and extracting restores what 7-Zip restores: the tests compare the two. Whatever is out of the ordinary goes to 7-Zip as before: passwords, volumes, damaged or unusual archives, archives that can be read in two ways, and the levels Maximum and Ultra, whose slower deflate makes smaller archives. At Normal an archive comes out about 3% larger than 7-Zip made it.

## 1.1.0

What WinRAR does and OpenZip did not do yet.

- **Copy and paste.** ⌘C puts what is selected in an archive on the clipboard, to be pasted in the Finder or in another archive, and ⌘V pastes files into the folder a window shows.
- **Passwords in the keychain.** A password is remembered if you say so where you type it. OpenZip tries what it remembers before it asks, and offers it for a new archive. Settings → Passwords lists them and forgets them.
- **Archives that extract themselves on Windows.** A 7z archive can be made an .exe that opens there without extra software.
- **Recovery volumes** for RAR archives in volumes, and Rebuild Missing Volumes, which makes a lost volume again.
- **Export File List** writes everything in an archive, with sizes, dates and checksums, as CSV or as text.
- **Benchmark** runs 7-Zip’s own test and says how fast this Mac compresses and decompresses.
- The list of an archive takes the keyboard whenever its window opens. Arrow keys, Space and ⌘C used to wait for a click now and then.

## 1.0.1

- **Quiet in the Finder.** “Extract Here” and the other commands in the Finder’s menu no longer bring up the welcome window next to their work, and OpenZip leaves again when the work is done.
- **RAR keeps installing.** RARLAB has renamed its package for Apple silicon and taken the one for Intel Macs off its page. The download in the settings finds both: for an Intel Mac that is RAR 7.23, the last one made for it.
- **Windows that fit.** The New Archive window opens as tall as its form and stays on the screen when it grows, instead of slipping behind the Dock. Each pane of the settings has the height it needs, and the welcome window shows its recent archives without cutting off the last. None of them scrolls anymore.

## 1.0.0

The first release.

- **Archives open like folders.** A window shows what is in an archive, with a sidebar of its folders, columns to sort by, a search field and Quick Look, without extracting anything.
- **Archives are changed in place.** Add files by dropping them in, delete, rename, move, make folders. The archive is rewritten, not extracted and packed again.
- **Fifty formats to open.** ZIP, 7z, RAR, TAR, GZ, BZ2, XZ, Zstandard, ISO, DMG, CAB, WIM, CPIO, RPM, DEB and more, including archives split into volumes and encrypted ones.
- **Seven to create.** ZIP, 7z, TAR, TAR.GZ, TAR.BZ2, TAR.XZ and WIM, with compression levels, AES-256 passwords, hidden file names, split volumes and profiles to keep settings in. RAR too, where RARLAB’s RAR is installed: with recovery records, locking and repair.
- **At home in the Finder.** “Extract Here”, “Compress to ZIP” and the rest in the Finder’s context menu, drag files out of an archive and into it, and drop anything on the Dock icon.
- **Careful with what it extracts.** The quarantine of a downloaded archive is passed on to its content, resource forks are folded back into their files, and nothing is written to the destination before an extraction is complete.
- **Light.** A native app in Swift, with 7-Zip in a process of its own doing the reading and writing.
