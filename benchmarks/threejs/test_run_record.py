"""Check the comparison harness records and the published summary derivation."""

import hashlib
import json
from pathlib import Path, PureWindowsPath
from tempfile import TemporaryDirectory
import unittest

from run import portable_argument
from summarize import median, statistics, summarize


class PortableArgumentTests(unittest.TestCase):
    def setUp(self):
        self.root = Path("/checkout/Diff3D.jl")
        self.inside = self.root / "benchmarks/threejs/results"
        self.outside = Path("/var/tmp/comparison-output")

    def portable(self, argument, output):
        return portable_argument(argument, root=self.root, output=output)

    def test_repository_paths_become_placeholders(self):
        for output in (self.inside, self.outside):
            with self.subTest(output=output):
                self.assertEqual(
                    self.portable(str(self.root / "benchmarks/threejs/run.py"), output),
                    "<repo>/benchmarks/threejs/run.py")
                self.assertEqual(self.portable(f"--project={self.root}", output), "--project=<repo>")

    def test_output_paths_become_placeholders(self):
        for output in (self.inside, self.outside):
            with self.subTest(output=output):
                self.assertEqual(self.portable(str(output / "fixtures/browser.json"), output),
                                 "<output>/fixtures/browser.json")
                self.assertEqual(self.portable(str(output), output), "<output>")

    def test_output_inside_the_repository_is_replaced_first(self):
        # The repository prefix also matches, so the more specific one must win.
        self.assertEqual(self.portable(str(self.inside / "html"), self.inside), "<output>/html")

    def test_external_absolute_paths_keep_only_the_program_name(self):
        for argument, expected in (("/opt/python-env/bin/python", "python"),
                                   ("/usr/local/bin/node", "node"),
                                   (r"C:\tools\bin\julia.exe", "julia.exe"),
                                   (r"\\server\share\bin\python.exe", "python.exe")):
            with self.subTest(argument=argument):
                self.assertEqual(self.portable(argument, self.outside), expected)

    def test_windows_repository_and_output_use_portable_separators(self):
        root = PureWindowsPath(r"C:\checkout\Diff3D.jl")
        output = root / "results"
        for argument, expected in ((r"c:\checkout\Diff3D.jl\results\html\scene.html", "<output>/html/scene.html"),
                                   (f"--project={root}", "--project=<repo>"),
                                   (str(root / "results-old/log"), "<repo>/results-old/log"),
                                   (str(root.parent / "Diff3D.jl-old/tool.exe"), "tool.exe")):
            with self.subTest(argument=argument):
                self.assertEqual(portable_argument(argument, root=root, output=output), expected)

    def test_relative_arguments_and_options_are_unchanged(self):
        for argument in ("julia", "node", "--startup-file=no", "--browser", "chromium",
                         "--order", "diff3d-first", "benchmarks/threejs/run.py"):
            with self.subTest(argument=argument):
                self.assertEqual(self.portable(argument, self.outside), argument)

    def test_no_recorded_argument_stays_absolute(self):
        command = [str(self.root / "x"), f"--project={self.root}", str(self.outside / "y"),
                   "/opt/python-env/bin/python", "julia", "--order", "three-first"]
        for output in (self.inside, self.outside):
            with self.subTest(output=output):
                recorded = [self.portable(argument, output) for argument in command]
                self.assertFalse([value for value in recorded if Path(value).is_absolute()])


class TimingStatisticsTests(unittest.TestCase):
    def test_nearest_rank_percentile_matches_the_published_definition(self):
        # ceil(0.95 * 21) = 20, so the 20th of 21 sorted samples is quoted.
        samples = [float(value) for value in range(21, 0, -1)]
        self.assertEqual(statistics(samples), {
            "samples": 21, "minimum_ms": 1.0, "median_ms": 11.0,
            "p95_nearest_rank_ms": 20.0, "maximum_ms": 21.0})

    def test_single_sample_is_its_own_statistic(self):
        self.assertEqual(statistics([2.5]), {
            "samples": 1, "minimum_ms": 2.5, "median_ms": 2.5,
            "p95_nearest_rank_ms": 2.5, "maximum_ms": 2.5})

    def test_even_sample_count_averages_the_middle_pair(self):
        self.assertEqual(median([1.0, 2.0, 3.0, 5.0]), 2.5)
        # ceil(0.95 * 4) = 4, so an even distribution quotes its maximum.
        self.assertEqual(statistics([5.0, 1.0, 3.0, 2.0])["p95_nearest_rank_ms"], 5.0)

    def test_unsorted_input_is_ordered_before_summarising(self):
        self.assertEqual(statistics([9.0, 1.0, 5.0]),
                         statistics([1.0, 5.0, 9.0]))

    def test_an_empty_distribution_is_rejected(self):
        with self.assertRaises(ValueError):
            statistics([])


class SummaryEvidenceTests(unittest.TestCase):
    def test_summary_requires_all_raw_files_and_verifies_their_hashes(self):
        with TemporaryDirectory() as temporary:
            directory = Path(temporary)
            files = {
                "fixtures.log": "fixture generation complete\n",
                **{f"projection-diff3d-{i}.toml":
                   'julia = "1.13"\ncpu = "test"\nthreads = 1\nopt_level = 2\n'
                   'diff3d_version = "2.1"\nforwarddiff_version = "1.5"\nresults = []\n'
                   for i in (1, 2)},
                **{f"projection-three-{i}.json": json.dumps(dict(
                    status="passed", three_revision="186", node="test", os="test", arch="test",
                    cpu="test", fixture_sha256="test", results=[])) for i in (1, 2)},
                **{f"browser-{i}.json": json.dumps(dict(
                    browser="chromium", browser_version="test", python="test", results=[]))
                   for i in (1, 2)},
            }
            for name, contents in files.items():
                (directory / name).write_bytes(contents.encode())
            hashes = {name: hashlib.sha256(contents.encode()).hexdigest()
                      for name, contents in files.items()}
            run = dict(status="passed", revision="test", files_sha256=hashes, os="test",
                       arch="test", cpu_count=1, load_average_start=None, load_average_end=None,
                       started_unix_seconds=0, finished_unix_seconds=1)

            def write_run():
                (directory / "run.json").write_text(json.dumps(run))

            write_run()
            self.assertEqual(summarize(directory)["raw_files_verified"], len(files))
            (directory / "fixtures.log").unlink()
            with self.assertRaisesRegex(ValueError, "recorded file is missing: fixtures.log"):
                summarize(directory)
            (directory / "fixtures.log").write_text("different log\n")
            with self.assertRaisesRegex(ValueError, "SHA-256 mismatch.*fixtures.log"):
                summarize(directory)
            hashes.pop("browser-2.json")
            write_run()
            with self.assertRaisesRegex(ValueError, "source reports missing.*browser-2.json"):
                summarize(directory)


if __name__ == "__main__":
    unittest.main()
