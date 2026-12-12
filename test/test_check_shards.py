"""Check that release coverage validation rejects incomplete or misleading reports."""

from copy import deepcopy
import unittest

from check_shards import validate_reports


class CoverageValidation(unittest.TestCase):
    def setUp(self):
        self.reports = [
            dict(status="passed", revision="candidate", suite_sha256="a" * 64,
                 all_units=["math", "render", "include: regression.jl"],
                 allocation_assertions=True, opt_level=2, compile_enabled=1,
                 encountered_units=3, shard=index, shards=2,
                 unit_ids=list(range(index, 4, 2)), julia="1.13.5", os="Linux", arch="x86_64")
            for index in (1, 2)
        ]

    def validate(self, reports):
        return validate_reports(reports, groups=1, revision="candidate")

    def test_complete_partition(self):
        self.assertEqual(self.validate(self.reports), [("1.13.5", "Linux", "x86_64")])

    def test_unsupported_runtime_even_when_all_shards_agree(self):
        for version in ("1.12.7", "1.14.0", "1.130.0", "1.13"):
            reports = [dict(report, julia=version) for report in self.reports]
            with self.subTest(version=version), self.assertRaisesRegex(ValueError, "Julia 1.13"):
                self.validate(reports)

    def test_release_platforms(self):
        reports = [dict(report, os=os, arch=arch)
                   for os, arch in (("Linux", "x86_64"), ("Darwin", "aarch64"), ("NT", "x86_64"))
                   for report in self.reports]
        self.assertEqual(len(validate_reports(reports, groups=3, revision="candidate")), 3)
        with self.assertRaises(ValueError):
            validate_reports(reports[:-2], groups=3, revision="candidate")

    def test_missing_or_duplicate_shards(self):
        for reports in ([], self.reports[:1], self.reports + self.reports[:1]):
            with self.subTest(reports=len(reports)), self.assertRaises(ValueError):
                self.validate(reports)

    def test_invalid_evidence(self):
        changes = (
            ("status", "failed"), ("revision", "older"), ("suite_sha256", "b" * 64),
            ("all_units", ["math"]), ("allocation_assertions", False), ("opt_level", 0),
            ("compile_enabled", 3), ("encountered_units", 2), ("unit_ids", []),
            ("unit_ids", [2, 2]), ("unit_ids", [1]), ("shard", 0), ("shards", 3),
            ("julia", "1.13.4"), ("os", "Darwin"), ("arch", ""),
        )
        for key, value in changes:
            reports = deepcopy(self.reports)
            reports[1][key] = value
            with self.subTest(key=key, value=value), self.assertRaises(ValueError):
                self.validate(reports)


if __name__ == "__main__":
    unittest.main()
