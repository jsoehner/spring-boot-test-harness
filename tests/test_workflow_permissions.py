"""
Regression tests for GitHub Actions workflow permission hardening.

These tests guard against the CodeQL finding
`actions/missing-workflow-permissions` (CWE-275): a workflow that omits an
explicit `permissions` block inherits the default write-scoped GITHUB_TOKEN,
which is over-privileged for a read-only CI job.

Implemented as a unittest.TestCase so it is discoverable by both pytest and
the standard `unittest discover` runner. It is dependency-free (PyYAML is not a
project requirement) and parses the workflow YAML with a minimal
indentation-aware reader.
"""

import re
import unittest
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parent.parent
WORKFLOW_PATH = REPO_ROOT / ".github" / "workflows" / "reusable-harness.yml"

# Permission scopes that can imply repository write access.
WRITE_SCOPES = {
    "contents",
    "actions",
    "checks",
    "deployments",
    "discussions",
    "issues",
    "packages",
    "pages",
    "pull_requests",
    "security_advisories",
    "statuses",
}


def _strip_comment(line: str) -> str:
    """Remove trailing YAML comments (unquoted) from a line."""
    in_single = False
    in_double = False
    for idx, ch in enumerate(line):
        if ch == "'" and not in_double:
            in_single = not in_single
        elif ch == '"' and not in_single:
            in_double = not in_double
        elif ch == "#" and not in_single and not in_double:
            return line[:idx]
    return line


def _parse_top_level_mapping(text: str, key: str):
    """
    Return the nested mapping under a top-level key, or None if absent.

    Handles the simple two-level structure used by GitHub workflow
    `permissions` blocks (scope -> value), which is sufficient here.
    """
    result = {}
    inside = False
    for raw in text.splitlines():
        stripped = _strip_comment(raw).rstrip()
        if not stripped:
            continue

        indent = len(stripped) - len(stripped.lstrip(" "))
        content = stripped.strip()

        if indent == 0:
            if inside and content != f"{key}:":
                break
            if content == f"{key}:":
                inside = True
            continue

        if not inside:
            continue

        if indent == 2 and ":" in content:
            scope, _, value = content.partition(":")
            result[scope.strip()] = value.strip()

    return result if inside else None


class WorkflowPermissionsTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not WORKFLOW_PATH.is_file():
            raise unittest.SkipTest(f"Workflow file not found: {WORKFLOW_PATH}")
        cls.workflow_text = WORKFLOW_PATH.read_text(encoding="utf-8")

    def test_workflow_exists(self):
        """The reusable harness workflow file is present and non-empty."""
        self.assertTrue(self.workflow_text.strip(), "Workflow file is empty")

    def test_declares_explicit_permissions_block(self):
        """
        A top-level `permissions` block must exist so the GITHUB_TOKEN is not
        left at its default write-scoped value (actions/missing-workflow-permissions).
        """
        permissions = _parse_top_level_mapping(self.workflow_text, "permissions")
        self.assertIsNotNone(
            permissions,
            "Workflow must declare an explicit top-level `permissions` block "
            "to satisfy actions/missing-workflow-permissions (CWE-275).",
        )

    def test_permissions_are_least_privilege(self):
        """
        Declared permissions must be read-only. `contents: read` is the correct
        minimal scope for checkout/build steps; no write scopes may be granted.
        """
        permissions = _parse_top_level_mapping(self.workflow_text, "permissions")
        self.assertIsNotNone(permissions, "Missing top-level permissions block")

        for scope, value in permissions.items():
            if scope in WRITE_SCOPES:
                self.assertEqual(
                    value,
                    "read",
                    f"Permission scope '{scope}' is granted write access "
                    f"(value={value!r}); expected read-only least privilege.",
                )

        self.assertEqual(
            permissions.get("contents"),
            "read",
            "Least-privilege baseline requires `contents: read`.",
        )

    def test_no_write_scopes_anywhere_in_file(self):
        """
        Defense-in-depth: no `contents: write` (or other write scope) may appear
        anywhere in the file, even in a job-level override.
        """
        write_pattern = re.compile(
            r"^\s*(?:contents|actions|checks|deployments|issues|packages|"
            r"pull_requests|statuses|security_advisories):\s*write\s*$",
            re.MULTILINE,
        )
        matches = write_pattern.findall(self.workflow_text)
        self.assertFalse(matches, f"Found write-scoped permission(s): {matches}")


if __name__ == "__main__":
    unittest.main()