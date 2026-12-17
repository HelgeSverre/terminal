# Pinned Unicode data

The generators and corpus test use only committed inputs; network access is
not required. Grapheme/width behavior is Unicode18; search lowercase
deliberately stays on Unicode17.

## Unicode18 graphemes and terminal widths

- `GraphemeBreakTest-18.0.0.txt` is a byte-for-byte copy of the existing 853-case
  fixture, including its Unicode copyright and terms-of-use notice. Its license
  is retained in `LICENSE-UNICODE`. SHA-256:
  `b0cf047ee94485bbdc846de2b902f5f8a815f6b674f9d04223cddadd91c9df31`.
- `grapheme-ranges-18.0.0.txt` contains 1,626 ordered `lower;upper;category`
  records (hexadecimal scalar bounds) extracted from the pinned
  `unicode-segmentation` generated `grapheme_cat_table`. `Any` is recorded as
  `Other`, exactly as the existing Swift generator did. No ranges are merged,
  reordered or inferred from the platform's Unicode version.
- `terminal-width-18.0.0.json` contains the exact non-CJK lookup arrays/ranges
  previously extracted from `unicode-width` 0.2.3 `src/gen/tables.rs`. Compact
  three-byte range endpoints have already been decoded little-endian, matching
  the former generator. It contains data, not a new width algorithm.
- `spacing-marks-18.0.0.txt` contains 194 ordered `lower;upper` records
  (hexadecimal scalar bounds): every scalar of general category `Mc` in
  `DerivedGeneralCategory-18.0.0.txt` except the six whose
  `Indic_Syllabic_Category` in `IndicSyllabicCategory-18.0.0.txt` is `Virama`.
  The width generator gives these at least one cell, as wcwidth does; the
  pinned unicode-width table counts the 61 that are also `Grapheme_Extend` as
  zero. It is Unicode data under `LICENSE-UNICODE`.
- `unicode18-inputs.json` records the upstream-source hashes and each neutral
  input's hash/size. Both Swift generators also pin their input hashes in code;
  changing data requires a deliberate generator update. The corpus test checks
  its own frozen checksum before exercising the segmenter.

The grapheme range source is Copyright 2012–2018 The Rust Project Developers;
the width source is Copyright 2012–2026 The Rust Project Developers. These
derived tables are used under the upstream MIT license in `LICENSE-MIT`.
Keep this attribution and license.
The Unicode test fixture retains its separate original notice.

From the repository root, regenerate the checked-in runtime sources with:

```shell
mkdir -p target/native
xcrun swiftc -parse-as-library tools/GenerateUnicode18.swift -o target/native/generate-unicode18
target/native/generate-unicode18
just unicode-width
```

`just unicode-width` runs `dev unicode-width` (`tools/Dev/UnicodeWidthTables.swift`),
and `UnicodeWidthTablesTests` checks that the checked-in tables are what it
makes. To extract `spacing-marks-18.0.0.txt` again, download the two Unicode
18.0.0 files and pass them; their SHA-256 must match `unicode18-inputs.json`:

```shell
just unicode-width --spacing-marks DerivedGeneralCategory.txt IndicSyllabicCategory.txt
```

The grapheme generator stores the exact categories in deduplicated 256-scalar
pages, with two four-bit categories per byte. The pinned range input remains
the exhaustive test oracle; it is not duplicated in the runtime table. Width
tables and Unicode semantics are unchanged.

## Unicode17 search lowercase

`unicode17-lowercase.txt` contains every non-identity full lowercase mapping
for each of the 1,112,064 valid Unicode scalars under Unicode `17.0.0`. The
record file SHA-256 is
`35e8335ca053474f0baa2ac0525b062468b684253a99377e84563bc5033b9cd0`.

The checked-in Swift generator validates that checksum and writes
`Sources/TerminalEngine/Text/UnicodeLowercase.swift`. A clean clone can reproduce the runtime table
without Foundation Unicode data:

```shell
xcrun swiftc -parse-as-library tools/unicode/GenerateUnicodeLowercase.swift \
  -o target/native/generate-unicode-lowercase
target/native/generate-unicode-lowercase \
  tools/unicode/unicode17-lowercase.txt Sources/TerminalEngine/Text/UnicodeLowercase.swift
```

The exhaustive `unicode-lowercase` test regenerates the same canonical records
from the Swift runtime mapping and asserts the frozen SHA-256 independently of
the generated source file.
