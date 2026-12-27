#!/usr/bin/env python3
"""Check the finite type roster. Set S9_CLICKHOUSE to also run native SQL witnesses."""

from dataclasses import FrozenInstanceError
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

from mergetree_types_cases import CASES, Case


class TypeRegistryTests(unittest.TestCase):
    def setUp(self):
        self.cases = {case.key: case for case in CASES}
        self.types = {case.sql_type for case in CASES}

    def test_contract_and_immutability(self):
        self.assertIsInstance(CASES, tuple)
        self.assertEqual(len(self.cases), len(CASES))
        self.assertEqual(len(self.types), len(CASES))
        self.assertTrue(CASES)
        for case in CASES:
            with self.subTest(case=case.key):
                self.assertRegex(case.key, r"^[a-z][a-z0-9_]*$")
                self.assertEqual(case.projection, "v")
                self.assertIn("number", case.expression)
                self.assertNotIn(";", case.expression)
                self.assertNotIn(";", case.sql_type)
                self.assertTrue(not case.settings or case.settings.startswith(","))
        with self.assertRaises(FrozenInstanceError):
            CASES[0].key = "changed"
        self.assertEqual(Case("test", "UInt8", "number").projection, "v")

    def test_scalar_widths_and_parameters(self):
        for prefix in ("Int", "UInt"):
            for width in (8, 16, 32, 64, 128, 256):
                self.assertIn(f"{prefix}{width}", self.types)
        self.assertTrue({"Float32", "Float64", "BFloat16", "Bool", "String",
                         "Date", "Date32", "DateTime", "Time", "UUID", "IPv4", "IPv6"} <= self.types)
        for width, maximum in ((32, 9), (64, 18), (128, 38), (256, 76)):
            self.assertTrue(any(re.fullmatch(r"Decimal\((\d+), (\d+)\)", t)
                                and (int(re.fullmatch(r"Decimal\((\d+), (\d+)\)", t)[1]) <= maximum)
                                and (width == 32 or int(re.fullmatch(r"Decimal\((\d+), (\d+)\)", t)[1])
                                     > {64: 9, 128: 18, 256: 38}[width])
                                for t in self.types))
        for unit in ("Nanosecond", "Microsecond", "Millisecond", "Second", "Minute",
                     "Hour", "Day", "Week", "Month", "Quarter", "Year"):
            self.assertIn(f"Interval{unit}", self.types)
        for prefix in ("Enum8(", "Enum16(", "FixedString(", "DateTime64(", "Time64("):
            self.assertTrue(any(t.startswith(prefix) for t in self.types), prefix)

    def test_recursive_and_nominal_families(self):
        for prefix in ("Nullable(", "LowCardinality(", "Array(", "Tuple(", "Map(",
                       "Nested(", "Variant(", "JSON", "QBit(", "AggregateFunction(",
                       "SimpleAggregateFunction("):
            self.assertTrue(any(t.startswith(prefix) for t in self.types), prefix)
        self.assertIn("Dynamic", self.types)
        self.assertTrue({"Point", "MultiPoint", "LineString", "Ring", "MultiLineString",
                         "Polygon", "MultiPolygon", "Geometry"} <= self.types)
        for element in ("Int8", "BFloat16", "Float32", "Float64"):
            self.assertIn(f"QBit({element}, 16)", self.types)
        self.assertIn("QBit(Int8, 16, 8)", self.types)
        for name in ("count", "sum", "sumWithOverflow", "sumKahan", "avg", "min", "max",
                     "groupBitAnd", "groupBitOr", "groupBitXor"):
            self.assertTrue(any(t.startswith(f"AggregateFunction({name},") or
                                t == f"AggregateFunction({name})" for t in self.types), name)
        for name in ("any", "anyLast", "any_respect_nulls", "anyLast_respect_nulls",
                     "min", "max", "sum", "sumWithOverflow", "groupBitAnd", "groupBitOr",
                     "groupBitXor", "sumMap", "minMap", "maxMap", "groupArrayArray",
                     "groupArrayLastArray(3)", "groupUniqArrayArray",
                     "groupUniqArrayArrayMap", "timeSeriesGroupArray"):
            self.assertTrue(any(t.startswith(f"SimpleAggregateFunction({name},") for t in self.types), name)

    def test_specialized_recursive_witnesses_and_nulls(self):
        self.assertTrue({"array_json", "array_dynamic", "array_variant", "array_qbit",
                         "nullable_qbit", "array_aggregate_sum", "nested", "array_tuple",
                         "array_nullable_decimal", "low_cardinality_nullable_uint64"} <= self.cases.keys())
        for key in ("nullable_int64", "nullable_string", "low_cardinality_nullable_string",
                    "low_cardinality_nullable_uint64", "array_nullable_int64",
                    "array_nullable_decimal", "nullable_qbit", "aggregate_sum_nullable"):
            self.assertIn("NULL", self.cases[key].expression)
        for key in ("variant", "dynamic", "json"):
            self.assertIn("number", self.cases[key].expression)
        for key in ("variant", "array_variant", "geo_geometry"):
            self.assertEqual(self.cases[key].settings,
                             ", use_compact_variant_discriminators_serialization=0")
        self.assertEqual(self.cases["json_typed"].sql_type, "JSON(max_dynamic_paths=8, id UInt64)")


@unittest.skipUnless(os.environ.get("S9_CLICKHOUSE"), "set S9_CLICKHOUSE to exercise native SQL")
class NativeRegistryTests(unittest.TestCase):
    def test_datetime64_without_timezone_is_host_independent(self):
        executable = str(Path(os.environ["S9_CLICKHOUSE"]).resolve(strict=True))
        case = next(c for c in CASES if c.key == "datetime64_s3")
        outputs = []
        for timezone in ("UTC", "America/Los_Angeles", "Europe/Moscow"):
            with self.subTest(timezone=timezone), tempfile.TemporaryDirectory(prefix="s9-tz-") as tmp:
                sql = (f"CREATE TABLE probe (pk UInt64, v {case.sql_type} CODEC(LZ4)) "
                       "ENGINE=MergeTree ORDER BY pk; "
                       f"INSERT INTO probe SELECT number, {case.expression} FROM numbers(5); "
                       "SELECT v FROM probe ORDER BY pk FORMAT RowBinary")
                command = [executable, "local", "--path", tmp, "--max_threads=2",
                           "--max_insert_threads=1", "--multiquery", "--query", sql]
                result = subprocess.run(command, env={**os.environ, "TZ": timezone},
                                        capture_output=True, timeout=30)
                self.assertEqual(result.returncode, 0, result.stderr.decode(errors="replace"))
                self.assertEqual(len(result.stdout), 5 * 8)
                outputs.append(result.stdout)
        self.assertEqual(len(set(outputs)), 1)

    def test_all_create_insert_check_and_rowbinary(self):
        executable = str(Path(os.environ["S9_CLICKHOUSE"]).resolve(strict=True))
        with tempfile.TemporaryDirectory(prefix="s9-types-") as tmp:
            for case in CASES:
                with self.subTest(case=case.key):
                    sql = (
                        "DROP TABLE IF EXISTS probe; "
                        f"CREATE TABLE probe (pk UInt64, v {case.sql_type} CODEC(LZ4)) "
                        "ENGINE=MergeTree ORDER BY pk SETTINGS min_rows_for_wide_part=0, "
                        f"min_bytes_for_wide_part=0{case.settings}; "
                        f"INSERT INTO probe SELECT number, {case.expression} FROM numbers(5); "
                        "SELECT type FROM system.columns WHERE table='probe' AND name='v' FORMAT TSVRaw; "
                        "CHECK TABLE probe FORMAT TSVRaw; "
                        f"SELECT {case.projection} FROM probe ORDER BY pk FORMAT RowBinary; "
                        "DROP TABLE probe"
                    )
                    command = [executable, "local", "--path", str(Path(tmp) / "db"),
                               "--max_threads=2", "--max_insert_threads=1", "--flatten_nested=0",
                               "--allow_suspicious_low_cardinality_types=1", "--multiquery", "--query", sql]
                    result = subprocess.run(command, capture_output=True, timeout=30)
                    self.assertEqual(result.returncode, 0, result.stderr.decode(errors="replace"))
                    type_name, check, payload = result.stdout.split(b"\n", 2)
                    self.assertEqual(type_name.decode(), case.sql_type)
                    self.assertEqual(check.split(b"\t")[1], b"1")
                    self.assertTrue(payload)


if __name__ == "__main__":
    unittest.main()
