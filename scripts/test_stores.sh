#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mutian-stores.XXXXXX")"
trap 'rm -rf "$TEST_DIR"' EXIT
swiftc "$ROOT_DIR"/MuTian/Models/{Book,Classification,LibraryRoot,Selection,DownloadTask}.swift \
  "$ROOT_DIR"/MuTian/Support/{AppPaths,FileTypeDetector,NaturalSort,SnapshotWriter,DownloadLogStore}.swift \
  "$ROOT_DIR"/MuTian/Services/{LibraryMaintenance,EditionCatalog,PublicationMetadata,EpubArchive,ReaderOutline,ImportPreview,LibraryPathRepair,FolderScanner,MetadataParser,BookNameParser,BookRecognition,LibraryCSV,PageRecordMerger}.swift \
  "$ROOT_DIR"/MuTian/Stores/{LibraryBrowseSummary,LibraryStore,LibraryStore+Editions,DownloadTaskStore,SettingsStore}.swift \
  "$ROOT_DIR"/Tests/StoreTests/{StoreRegressionChecks,ModernCatalogChecks,EditionCatalogChecks,LibraryMaintenanceChecks}.swift -o "$TEST_DIR/store-checks"
"$TEST_DIR/store-checks" "$@"
