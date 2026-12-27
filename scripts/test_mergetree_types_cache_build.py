"""Falsifiers for the generated MarkCache instrumentation harness."""

import unittest

import wide_cache_build as build


class WideCacheBuildTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.source = build.harness_source()
        cls.original = (build.HARNESS / "read_rows.cpp").read_text()

    def test_cache_modes_are_process_scoped_and_empty_is_reset_outside_scan(self):
        source = self.source
        self.assertIn('key == "--mark-cache"', source)
        self.assertIn('options.mark_cache_mode != "null" && options.mark_cache_mode != "empty" && options.mark_cache_mode != "warm"', source)
        self.assertIn('table.context->setMarkCache("LRU", 64ULL * 1024 * 1024, 0.5)', source)
        self.assertIn("reader_settings.save_marks_in_cache = mark_cache != nullptr;", source)
        self.assertIn('if (options.mark_cache_mode == "empty" && mark_cache)', source)
        self.assertIn("mark_cache->clear();", source)
        reset = source.index("mark_cache->clear();")
        scan = source.index("scanMatrixOnce(options, table, oracle, exported, scan_index++")
        self.assertLess(reset, scan)

    def test_profile_event_witnesses_enclose_existing_prepare_and_read_timers(self):
        source = self.source
        for event in ("MarkCacheHits", "MarkCacheMisses", "LoadedMarksFiles"):
            self.assertIn(f"ProfileEvents::{event}", source)
        self.assertIn("mark_cache_mode", source)
        self.assertIn("mark_cache_hits", source)
        self.assertIn("mark_cache_misses", source)
        self.assertIn("mark_cache_files", source)
        self.assertNotIn("WidePhases::", source)
        self.assertNotIn("WidePhases.h", source)

        for boundary in (
            "const auto prepare_started = Clock::now();",
            "const UInt64 prepare_ns = elapsedNanoseconds(prepare_started);",
            "const auto read_started = Clock::now();",
            "const UInt64 read_ns = elapsedNanoseconds(read_started);",
        ):
            self.assertEqual(source.count(boundary), self.original.count(boundary))

        matrix_start = source.index("void scanMatrixOnce(")
        matrix_end = source.index("int runMatrix(", matrix_start)
        matrix = source[matrix_start:matrix_end]
        hits_before = matrix.index("mark_cache_hits_before")
        prepare_start = matrix.index("const auto prepare_started = Clock::now();")
        read_end = matrix.index("const UInt64 read_ns = elapsedNanoseconds(read_started);")
        hits_after = matrix.index("const UInt64 mark_cache_hits =", read_end)
        self.assertLess(hits_before, prepare_start)
        self.assertLess(read_end, hits_after)

    def test_cache_pointer_is_passed_for_both_pinned_reader_signatures(self):
        source = self.source
        self.assertIn("nullptr, nullptr, mark_cache, nullptr, settings", source)
        self.assertIn("nullptr, mark_cache, nullptr, settings", source)
        self.assertIn("createReaderCompat(part_info, columns, native_table, ranges, reader_settings, mark_cache);", source)
        self.assertIn("mark_cache.get());", source)

    def test_json_witnesses_do_not_add_an_extra_object_closer(self):
        source = self.source
        self.assertIn('<< ",\\\"mark_cache_files\\\":" << mark_cache_files;', source)
        self.assertIn('std::cout << "}\\n" << std::flush;', source)
        self.assertNotIn("mark_cache_files << '}';", source)


if __name__ == "__main__":
    unittest.main()
