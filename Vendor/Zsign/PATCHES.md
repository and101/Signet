# Vendored zsign

Source: https://github.com/khcrysalis/Zsign-Package (branch `package`, commit `c4ba9da4283031c07efa03bce42c4b8602d22e73`), MIT licensed — see `LICENSE`.
Only `src/`, `swift/`, `Package.swift` and `LICENSE` were copied. Local patches are marked `PATCH(signet)`:

1. `src/bundle.cpp` — `SignFolder` wrote `embedded.mobileprovision` only when `bRemoveProvision` was **true**, and the
   CodeResources pass then deleted it for the same flag, so a profile was never embedded. The condition is now
   `!bRemoveProvision`. Without an embedded profile iOS refuses to install development/ad-hoc signed apps.
2. `swift/zsign.mm` — `zsign()` invoked its completion block without a nil check (crash when none is passed).
3. `src/archo.cpp` — expand wildcard application identifiers and matching keychain access groups in the
   executable's XML and DER entitlements using that executable's concrete bundle ID.
4. `src/bundle.cpp` — `SignNode` ignored the result of signing loose Mach-O files and, on iOS, returned success when
   the app's main executable couldn't be parsed. Both now fail signing (nested bundles without a readable
   executable are still skipped), so a damaged app no longer produces a "successful" IPA. The loose-file pass also
   skips each bundle's own executable, which it used to sign first without a bundle ID (failing silently for
   wildcard profiles) before signing it properly.
5. `src/macho.cpp` — `Free()` cleared the mapping pointer before `CloseFile()` could unmap it, so every inspection
   (`ListDylibs`, `InjectDyLib`, …) leaked a mapping of the binary, keeping its disk space reserved after deletion
   until the app quit. `Free()` now unmaps first, `CloseFile()` forgets the mapping after unmapping, and the
   destructor and `OpenFile()` release any mapping still open.

6. `src/bundle.cpp` — when renaming an app, extension and Watch app bundle IDs were rewritten with a substring
   replace, so renaming `com.foo` also changed `com.foobar.ext`. Only the old ID itself and IDs under it
   (`com.foo.widget`) are renamed now.

7. `swift/zsign.mm` — sign with a SHA-256 code directory only, not SHA-1 + SHA-256. Upstream made this the
   default (`fe1750d`); dual hashes are only needed for iOS 10 and earlier.

8. `swift/zsign.mm` — `checkCert` only knew the WWDR G1 and G3 issuers. It now uses the ones signing accepts: the
   p12's own CA chain or any embedded intermediate. (`certcheck.cpp` isn't part of the package.)
9. `src/archo.cpp` — `BuildCodeSignature` ignored failures building the CMS signature and the DER entitlements, so an
   app with no signature counted as signed. Both now fail signing.
10. `src/signing.cpp` — DER entitlements: integers were written with their value as the length (and 0 appended 512 MB),
    and dates, decimals and data hit an assert. Integers are encoded properly; the others fail signing.
11. `src/archo.cpp` — patch 3 added an integer 0 `keychain-access-groups` to wildcard entitlements without that key.
12. `src/common/sha.cpp`, `src/common/sha.h`, `src/signing.cpp` — SHA-1 and SHA-256 go through CommonCrypto on Apple
    platforms (OpenSSL elsewhere). The OpenSSL build the app links has no assembly, so its hashing ran in plain C,
    several times slower than CommonCrypto's hardware SHA. Resource files are hashed for both digests in one pass. The
    digests are unchanged: apart from nested binaries' signing times, CodeResources and CDHashes match the old build's.
13. `src/bundle.cpp`, `src/common/sha.cpp` — CodeResources files are hashed on several threads (GCD), read in 1 MiB
    pieces instead of mapped. A resource is hashed once per signing instead of again for every bundle around it; links
    and files that signing writes still are. The plist is still assembled in the same order. A file that can't be read now fails
    signing (a failed mapping used to give the digest of an empty file), a link to one included. Links that lead nowhere or to a folder hash
    as empty, as before; a link to a folder used to crash.
14. `src/bundle.cpp`, `src/bundle.h`, `swift/zsign.mm`, `swift/zsign.hpp`, `swift/zsign.swift` — a digest cache:
    `zsign()` takes a file of resource digests keyed by path, size and nanosecond modification time, skips files that
    still match, and saves new ones after signing. Mach-O files (by magic), links, CodeResources and
    `embedded.mobileprovision` are never cached, since signing changes them. `zsignPrehash` fills the cache for an
    unsigned app in the background; `zsignCancelPrehash` stops every one whose ticket (`zsignPrehashTicket`) was taken
    before it, and those save nothing. Files are only told apart by date and size, so the app passes no cache when it
    injects tweaks, whose files keep their own dates. zsign's own `.zsign_cache` is no longer written
    (signing is always forced, so it was never read).
15. `src/bundle.cpp` — the loose-file pass skipped only the current bundle's executable, so every nested bundle's
    executable was signed twice: once without its bundle ID, then again by its bundle. Executables of bundles in
    `folders` are now left to their bundle.
16. `src/macho.cpp`, `src/archo.cpp` — when a thin binary has no room for its signature, the load commands are updated
    and the file extended in place with `truncate`, instead of writing a whole copy and renaming it over. Rebuilt fat
    binaries get the original's permissions back (the copy used to be 0644, so binaries lost execute permission).
    The free load-command space is checked before any load command is changed, for all 16 bytes of the new command
    (upstream asked for 4, and could write over the start of the code). Thin binaries over 4 GB are refused.
17. `src/bundle.cpp`, `src/common/util.cpp`, `src/common/util.h` — finding what to sign walks the app once instead of
    twice, and reads the files' first bytes on several threads, skipping files whose digests are cached. Opening every
    file one by one took most of the signing time in apps with tens of thousands of files. The order is unchanged.
18. `src/signing.cpp` — a binary's page hashes are worked out on several threads.
19. `src/bundle.cpp` — a bundle's executable is found by the spelling its folder uses. An accented name can be written
    in two ways that the file system treats as one; if Info.plist used the other, the executable was listed in its own
    CodeResources, which signing it then broke.

## Upstream fixes

Picked from https://github.com/zhlynn/zsign (`master`), which the package branch hasn't merged:

- `a98b1ce` — signatures that pass macOS `codesign --verify`.
- `fe1750d` — DER entitlements in Apple's form (versioned wrapper, sorted keys, `true` as `0xff`). The CLI's
  SHA-256 default doesn't reach the package; see patch 7.
- `6c1870f` — support WWDR G2–G8 issuers and prefer the p12's own CA chain.
- `57e6463` — check that the p12's CA chain issued the leaf and pick a matching root.

The package branch's `src/openssl.h` lacked the G2, G4–G8 and RootCA G3 declarations and `m_caCerts`; they were
added by hand when applying these.

`SignetTests/SigningPipelineTests` cover patch 1: embedding by default and omitting when requested.
