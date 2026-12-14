"""
Regression tests for GitHub Actions cache poisoning remediation.

These tests guard against the CodeQL finding
`actions/cache-poisoning/poisonable-step` (CWE-349): a pip cache keyed by
`harness_engine/requirements.txt` derived from a checkout of an untrusted,
caller-controlled `harness-ref` allows an attacker to poison the shared cache
and replay malicious dependency content into later runs.

Implemented as a unittest.TestCase so it is discoverable by both pytest and
the standard `unittest discover` runner. It is dependency-free (PyYAML is not a
project requirement) and asserts directly against the workflow YAML text.
"""

import re
import unittest
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parent.parent
WORKFLOW_PATH = REPO_ROOT / ".github" / "workflows" / "reusable-harness.yml"


class CachePoisoningTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not WORKFLOW_PATH.is_file():
            raise unittest.SkipTest(f"Workflow file not found: {WORKFLOW_PATH}")
        cls.workflow_text = WORKFLOW_PATH.read_text(encoding="utf-8")

    def test_workflow_exists(self):
        """The reusable harness workflow file is present and non-empty."""
        self.assertTrue(self.workflow_text.strip(), "Workflow file is empty")

    def test_no_pip_cache_keyed_by_untrusted_content(self):
        """
        The setup-python step must not enable a pip cache keyed by
        `cache-dependency-path` pointing at files from the untrusted harness
        checkout (actions/cache-poisoning/poisonable-step, CWE-349).
        """
        self.assertNotRegex(
            self.workflow_text,
            r"cache:\s*\"pip\"",
            "setup-python must not cache pip: the cache key is derived from "
            "untrusted checked-out content (cache poisoning, CWE-349).",
        )
        self.assertNotIn(
            "cache-dependency-path",
            self.workflow_text,
            "cache-dependency-path must not reference files from the "
            "untrusted harness checkout (cache poisoning, CWE-349).",
        )

    def test_harness_ref_is_sha_validated(self):
        """
        A dedicated validation step must reject mutable branch/tag refs for
        `harness-ref` and require a full 40-character commit SHA, so dependency
        content cannot be swapped between cache-key computation and execution.
        """
        self.assertIn(
            "Validate Harness Ref",
            self.workflow_text,
            "Missing supply-chain validation step for harness-ref.",
        )
        self.assertRegex(
            self.workflow_text,
            r"\^\[0-9a-f\]\{40\}\$",
            "harness-ref validation must require a full 40-character commit SHA.",
        )


if __name__ == "__main__":
    unittest.main()