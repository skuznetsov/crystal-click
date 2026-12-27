"""Falsify Graviton target, provenance, pairing, and no-filtering guarantees."""

from copy import deepcopy
import unittest

import benchmark_wide_graviton as bench
import benchmark_wide_hot as hot
import benchmark_wide_reuse as reuse
import report_wide_graviton as report


def make_run(campaign):
    previous = report.previous_archive()
    baseline = previous[hot.GENERATORS[0]]["hosts"][bench.SOURCE_HOST]
    hot_host = campaign["hosts"][bench.SOURCE_HOST]
    old_sdk = baseline["sdk"]
    new_sdk = hot_host["new_sdk"]
    builds = {
            "old": dict(compiler=old_sdk["compiler"], platform=bench.HOST, flags=list(bench.CROSS_FLAGS),
                    sdk_sha256=old_sdk["sdk_sha256"], benchmark_sha256=old_sdk["benchmark_sha256"],
                    probe_sha256=old_sdk["probe_sha256"], binary_sha256="a" * 64,
                    baseline=dict(reuse.BASELINE), candidate=dict(reuse.CANDIDATE), object_sha256="b" * 64),
            "new": dict(compiler=new_sdk["compiler"], platform=bench.HOST, flags=list(bench.CROSS_FLAGS),
                    sdk_sha256=new_sdk["sdk_sha256"], benchmark_sha256=new_sdk["benchmark_sha256"],
                    probe_sha256=new_sdk["probe_sha256"], binary_sha256="c" * 64,
                    baseline=dict(reuse.BASELINE), candidate=dict(reuse.CANDIDATE), object_sha256="d" * 64),
    }
    cpp = dict(revision=baseline["cpp"]["revision"], harness=baseline["cpp"]["harness"],
               binary="e" * 64, platform="linux-x86_64")
    generators = {}
    for version in hot.GENERATORS:
        source = hot_host["generators"][version]
        generators[version] = dict(
            fixtures_sha256=source["fixtures_sha256"], generator=source["generator"],
            generator_sha256=source["generator_sha256"], rows=hot.ROWS, granularity=hot.ROWS,
            rounds=hot.ROUNDS, warmups=hot.WARMUPS, samples=hot.SAMPLES,
            cpp=dict(cpp), old_sdk=dict(source["old_sdk"]), prior_fixtures=dict(source["prior_fixtures"]),
            results=deepcopy(source["results"]))
    return dict(format=1, benchmark="mergetree_wide_graviton",
                host=dict(platform=bench.HOST, cpu="Neoverse-V3", os="Linux-test", python="3.12"), cpus=[0],
                measurement=bench.measurement(), hot_measurement=hot.measurement(), builds=builds, cpp=cpp,
                generators=generators, started="2026-01-01T00:00:00+00:00",
                finished="2026-01-01T00:01:00+00:00")


class GravitonReportTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.campaign = report.hot_archive()
        primary = make_run(cls.campaign)
        repeat = deepcopy(primary)
        repeat["started"] = "2026-01-01T00:01:01+00:00"
        repeat["finished"] = "2026-01-01T00:02:00+00:00"
        cls.data = dict(format=1, benchmark="mergetree_wide_graviton",
                        campaigns={"primary": primary, "repeat": repeat})

    def test_target_build_records_are_aarch64_cross_builds(self):
        report.validate(self.data, campaign=self.campaign)
        broken = deepcopy(self.data)
        broken["campaigns"]["primary"]["builds"]["new"]["platform"] = "linux-x86_64"
        with self.assertRaises(ValueError):
            report.validate(broken, campaign=self.campaign)
        broken = deepcopy(self.data)
        broken["campaigns"]["repeat"]["builds"]["old"]["flags"] = ["--release"]
        with self.assertRaises(ValueError):
            report.validate(broken, campaign=self.campaign)

    def test_per_generator_old_sdk_is_only_the_x86_warm_reference(self):
        report.validate(self.data, campaign=self.campaign)
        broken = deepcopy(self.data)
        version = hot.GENERATORS[0]
        broken["campaigns"]["primary"]["generators"][version]["old_sdk"]["platform"] = bench.HOST
        with self.assertRaises(ValueError):
            report.validate(broken, campaign=self.campaign)

    def test_repeat_rejects_changed_cpu_build_or_fixture(self):
        changes = (lambda run: run["cpus"].append(1),
                   lambda run: run["builds"]["new"].update(binary_sha256="f" * 64),
                   lambda run: run["generators"][hot.GENERATORS[0]].update(fixtures_sha256="0" * 64))
        for change in changes:
            broken = deepcopy(self.data)
            change(broken["campaigns"]["repeat"])
            with self.subTest(change=change), self.assertRaises(ValueError):
                report.validate(broken, campaign=self.campaign)

    def test_repeat_must_start_after_primary_finishes(self):
        broken = deepcopy(self.data)
        broken["campaigns"]["repeat"]["started"] = broken["campaigns"]["primary"]["finished"]
        with self.assertRaises(ValueError):
            report.validate(broken, campaign=self.campaign)

    def test_cpp_builder_platform_is_metadata_and_reader_fd_reads_are_not(self):
        report.validate(self.data, campaign=self.campaign)
        broken = deepcopy(self.data)
        scan = broken["campaigns"]["primary"]["generators"][hot.GENERATORS[0]]["results"][0]
        scan["rounds"][0]["same_reader"]["scans"][hot.WARMUPS]["fd_reads"] = 1
        with self.assertRaises(ValueError):
            report.validate(broken, campaign=self.campaign)

    def test_csv_has_two_campaigns_and_summarizes_every_numeric_case(self):
        rows = report.summary(self.data)
        self.assertEqual(len(rows), 2 * len(hot.GENERATORS) * 10)
        self.assertEqual({row["campaign"] for row in rows}, set(report.CAMPAIGNS))
        self.assertTrue(all("old_over_same_reader_ratio_p50" in row for row in rows))
        self.assertEqual(report.csv_text(rows).splitlines()[0].split(",")[0], "host")


if __name__ == "__main__":
    unittest.main()
