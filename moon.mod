name = "ihb2032/MoonFrame"

version = "0.10.0"

supported_targets = [ "wasm", "wasm-gc", "js", "native" ]

warnings = "+a-unnecessary_annotation-test_unqualified_package-unqualified_local_using-missing_invariant-missing_reasoning"

import {
  "moonbitlang/x@0.5.10",
  "moonbit-community/NyaCSV@0.3.4",
  "moonbitstack/moondb@0.3.3",
  "moonbitstack/moondate@0.2.2",
  "moonbitlang/mbtexcel@0.4.0",
  "gaato/lz4@0.1.1",
  "gaato/zstd@0.6.1",
  "gaato/snappy@0.1.1",
  "gaato/crc@0.1.1",
  "Milky2018/xml@0.6.1",
  "ihb2032/tervyx@0.2.0",
}

readme = "README.mbt.md"

repository = "https://github.com/ihb2032/MoonFrame"

license = "Apache-2.0"

keywords = [
  "dataframe",
  "tabular",
  "columnar",
  "data-analysis",
  "data-engineering",
  "polars",
  "arrow",
  "lakehouse",
  "sql",
  "visualization",
]

description = "A lightweight DataFrame and tabular-data library for MoonBit"
