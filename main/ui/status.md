# UI test: failure

```
Test Case '-[eLibraryUITests.ReaderUITests testLinks]' started.
2026-12-15 07:13:42.066 xcodebuild[12115:40132] [MT] IDELaunchParametersSnapshot: debugger version lookup failed for path '<nil>': noURL
Tests/UI/ReaderUITests.swift:119: error: -[eLibraryUITests.ReaderUITests testLinks] : Failed to get matching snapshot: No matches found for first query match sequence: `Descendants matching type Button` -> `Elements matching predicate 'label CONTAINS[c] "Back to page"'`, given input App element pid: 15153
Test Case '-[eLibraryUITests.ReaderUITests testLinks]' failed (87.810 seconds).
Test Suite 'ReaderUITests' failed at 2026-12-15 07:15:08.204.
	 Executed 1 test, with 1 failure (0 unexpected) in 87.810 (87.954) seconds
Test Suite 'eLibraryUITests.xctest' failed at 2026-12-15 07:15:08.205.
	 Executed 1 test, with 1 failure (0 unexpected) in 87.810 (87.955) seconds
Test Suite 'Selected tests' failed at 2026-12-15 07:15:08.206.
	 Executed 1 test, with 1 failure (0 unexpected) in 87.810 (87.961) seconds
```
