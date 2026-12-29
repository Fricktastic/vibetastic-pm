#!/usr/bin/env python3
"""Project-owned review policy in PROJECT.md: parsing, validation, doctor, installer (#50)."""

from pathlib import Path
import json
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "scripts"
sys.path.insert(0, str(SCRIPTS))

import project_policy  # noqa: E402

POLICY = SCRIPTS / "project_policy.py"
DOCTOR = SCRIPTS / "orchestrator-doctor.py"


class PolicyTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.pm = Path(self.temp.name)

    def tearDown(self):
        self.temp.cleanup()

    def write_project(self, frontmatter="", body=""):
        (self.pm / "PROJECT.md").write_text(f"---\nproject: x\n{frontmatter}---\n\n{body}")

    def test_missing_project_uses_generic_defaults(self):
        policy = project_policy.load(self.pm)
        self.assertEqual((policy["critic_round_cap"], policy["reviewer_fixup_round_cap"]), (2, 3))
        self.assertEqual(policy["errors"], [])
        self.assertEqual(set(policy["verify_tiers"]), {"R0", "R1", "R2"})
        # Framework defaults describe evidence kinds, never a platform.
        text = " ".join(policy["verify_tiers"].values()).lower()
        for word in ("ios", "simulator", "xcode", "view", "screenshot"):
            self.assertNotIn(word, text)

    def test_project_declares_caps_tiers_and_triggers(self):
        self.write_project(
            "critic_round_cap: 1\nreviewer_fixup_round_cap: 5   # busy project\n",
            "## Verify tiers\n\n- R0: unit tests\n- R1: fixture through the decoder\n"
            "  continued on a second line\n- R2: device check\n\n"
            "## Risk triggers\n\n- audio ownership\n- shared playback state\n\n## Notes\n- not policy\n")
        policy = project_policy.load(self.pm)
        self.assertEqual(policy["errors"], [])
        self.assertEqual((policy["critic_round_cap"], policy["reviewer_fixup_round_cap"]), (1, 5))
        self.assertEqual(policy["verify_tiers"]["R1"], "fixture through the decoder continued on a second line")
        self.assertEqual(policy["risk_triggers"], ["audio ownership", "shared playback state"])
        rendered = project_policy.render(policy)
        self.assertIn("audio ownership", rendered)
        self.assertIn("proves a change:**", rendered)          # declared: no default marker
        self.assertIn("pre-build critique:**", rendered)
        self.assertNotIn("not policy", rendered)

    def test_malformed_declarations_are_errors_and_fall_back(self):
        self.write_project(
            "critic_round_cap: two\nreviewer_fixup_round_cap: 0\n",
            "## Verify tiers\n- R0: a\n- R3: b\n\n## Risk triggers\n\n## Risk triggers\n- x\n")
        policy = project_policy.load(self.pm)
        joined = "\n".join(policy["errors"])
        self.assertIn("critic_round_cap", joined)
        self.assertIn("reviewer_fixup_round_cap", joined)
        self.assertIn("unknown verify tier R3", joined)
        self.assertIn("missing R1, R2", joined)
        self.assertIn("2 times", joined)
        self.assertEqual((policy["critic_round_cap"], policy["reviewer_fixup_round_cap"]), (2, 3))
        self.assertEqual(policy["verify_tiers"], project_policy.DEFAULT_VERIFY_TIERS)

    def test_default_path_classes(self):
        """Issue #35: the net-production-diff check and the fail-on-base overlay key on these."""
        policy = project_policy.load(self.pm)
        cases = {
            "GamedaytasticTests/ChainRunnerTests.swift": "test",   # the T078 test file
            "Gamedaytastic/Audio/ChainRunner.swift": "production",  # the T078 reverted fix
            "tests/test_merge.py": "test", "pkg/foo_test.go": "test", "web/a.spec.ts": "test",
            "src/__tests__/a.js": "test", "App/Fixtures/feed.json": "test",
            "README.md": "non_production", "Docs/guide.txt": "non_production",
            "LICENSE": "non_production", "app/Contest.swift": "production",
            "scripts/review_gate.py": "production", "pkg/testutil/x.go": "production",
        }
        for path, expected in cases.items():
            self.assertEqual(project_policy.classify(path, policy), expected, path)

    def test_project_declares_observations_and_path_classes(self):
        self.write_project(body=(
            "## Observations\n- a simulator screenshot at the merged SHA\n\n"
            "## Test paths\n- `Checks/`\n- *Spec.swift\n\n"
            "## Non-production paths\n- design/**\n"))
        policy = project_policy.load(self.pm)
        self.assertEqual(policy["errors"], [])
        self.assertEqual(policy["observations"], ["a simulator screenshot at the merged SHA"])
        self.assertEqual(project_policy.classify("App/Checks/A.swift", policy), "test")
        self.assertEqual(project_policy.classify("App/FooSpec.swift", policy), "test")
        self.assertEqual(project_policy.classify("design/x/y.sketch", policy), "non_production")
        # Declaring a class replaces the default: tests/ is no longer a test path here.
        self.assertEqual(project_policy.classify("tests/test_a.py", policy), "production")
        self.assertEqual(project_policy.classify("README.md", policy), "production")
        rendered = project_policy.render(policy)
        self.assertIn("a simulator screenshot at the merged SHA", rendered)
        self.assertIn("`Checks/`", rendered)

    def test_test_support_paths_overlay_but_stay_production(self):
        """Issue #58: test wiring in a production file (.pbxproj) is overlaid, not reclassified."""
        policy = project_policy.load(self.pm)
        self.assertEqual(policy["test_support_paths"], [])
        self.assertFalse(project_policy.is_test_support("App.xcodeproj/project.pbxproj", policy))
        self.assertNotIn("Test support paths", project_policy.render(policy))
        self.write_project(body="## Test support paths\n- *.pbxproj\n")
        policy = project_policy.load(self.pm)
        self.assertEqual(policy["errors"], [])
        self.assertEqual(policy["sources"]["test_support_paths"], "project")
        self.assertTrue(project_policy.is_test_support("App.xcodeproj/project.pbxproj", policy))
        self.assertFalse(project_policy.is_test_support("App/Main.swift", policy))
        self.assertEqual(project_policy.classify("App.xcodeproj/project.pbxproj", policy), "production")
        self.assertIn("`*.pbxproj`", project_policy.render(policy))
        self.write_project(body="## Test support paths\n- **\n")
        self.assertIn("match-everything", "\n".join(project_policy.load(self.pm)["errors"]))

    def test_match_everything_or_empty_path_class_is_an_error(self):
        self.write_project(body="## Test paths\n- **\n\n## Non-production paths\n\n## Notes\n")
        policy = project_policy.load(self.pm)
        joined = "\n".join(policy["errors"])
        self.assertIn("match-everything", joined)
        self.assertIn("non-production paths section is present", joined)
        # A glob that classifies everything as a test would empty every production diff:
        # the default must stay in force.
        self.assertEqual(policy["test_paths"], project_policy.DEFAULT_TEST_PATHS)

    def test_test_command_is_read_from_its_fenced_block(self):
        self.assertEqual(project_policy.test_command(self.pm), "")
        self.write_project(body="## Test command\n\n<!-- a comment with ```fences``` -->\n\n"
                                "```\nmake test ONLY=Foo\n```\n\n## Notes\n```\nnot it\n```\n")
        self.assertEqual(project_policy.test_command(self.pm), "make test ONLY=Foo")
        self.write_project(body="## Test command\n\n```\n\n```\n")
        self.assertEqual(project_policy.test_command(self.pm), "")
        # Two commands is not "the" suite command: refuse to guess which one verifies.
        self.write_project(body="## Test command\n\n```\nmake a\nmake b\n```\n")
        self.assertEqual(project_policy.test_command(self.pm), "")

    def test_commented_example_sections_are_not_policy(self):
        self.write_project(body="<!--\n## Risk triggers\n- example only\n-->\n")
        policy = project_policy.load(self.pm)
        self.assertEqual(policy["sources"]["risk_triggers"], "default")
        self.assertEqual(policy["errors"], [])

    def test_validate_cli_exit_codes(self):
        self.write_project("critic_round_cap: -1\n")
        bad = subprocess.run([sys.executable, POLICY, "--pm-dir", self.pm, "validate"],
                             capture_output=True, text=True)
        self.assertEqual(bad.returncode, 1, bad.stdout + bad.stderr)
        self.write_project("critic_round_cap: 3\n")
        good = subprocess.run([sys.executable, POLICY, "--pm-dir", self.pm, "validate"],
                              capture_output=True, text=True)
        self.assertEqual(good.returncode, 0, good.stderr)

    def test_example_ios_policy_is_valid_when_copied_into_a_project(self):
        example = (ROOT / "Docs/examples/policy-ios.md").read_text()
        (self.pm / "PROJECT.md").write_text(example)
        policy = project_policy.load(self.pm)
        self.assertEqual(policy["errors"], [])
        self.assertEqual(policy["sources"]["verify_tiers"], "project")
        self.assertEqual(policy["sources"]["risk_triggers"], "project")
        for key in ("observations", "test_paths", "non_production_paths", "test_support_paths"):
            self.assertEqual(policy["sources"][key], "project", key)
        self.assertEqual(project_policy.classify("AppUITests/LaunchTests.swift", policy), "test")
        self.assertEqual(project_policy.classify("App/Audio/ChainRunner.swift", policy), "production")

    def test_doctor_reports_invalid_policy(self):
        self.write_project("reviewer_fixup_round_cap: lots\n")
        report = subprocess.run([sys.executable, DOCTOR, "--pm-dir", self.pm, "--framework-dir",
                                 ROOT, "--json"], capture_output=True, text=True)
        data = json.loads(report.stdout)
        self.assertFalse(data["policy"]["ok"])
        self.assertFalse(data["ok"])
        self.assertIn("reviewer_fixup_round_cap", " ".join(data["policy"]["errors"]))
        self.write_project("reviewer_fixup_round_cap: 4\n")
        data = json.loads(subprocess.run([sys.executable, DOCTOR, "--pm-dir", self.pm, "--framework-dir",
                                          ROOT, "--json"], capture_output=True, text=True).stdout)
        self.assertTrue(data["policy"]["ok"])
        self.assertEqual(data["policy"]["reviewer_fixup_round_cap"], 4)

    def test_installer_never_touches_project_policy(self):
        framework = self.pm / "framework"
        (framework / "scripts").mkdir(parents=True)
        (framework / "ORCHESTRATOR.md").write_text("# Contract\n")
        (framework / "orchestrate.py").write_text("# fixture\n")
        for name in ("orchestrator-hook.py", "orchestrator-state.py", "plan-update.py", "pm_state.py",
                     "plan-lint.sh", "log-partner-burn.py", "partner_telemetry.py", "append-cost.py",
                     "orchestrator-routing.py", "dispatch-role.py", "spec-body-guard.py", "view_contract.py", "export-view-contract.py",
                     "handoff-volatile-hook.py", "playbook_gate.py"):
            (framework / "scripts" / name).write_text("# fixture\n")
        (framework / "playbooks").mkdir()
        (framework / "playbooks/critique.md").write_text("# fixture\n")
        self.write_project("critic_round_cap: 1\n", "## Risk triggers\n- audio ownership\n")
        before = (self.pm / "PROJECT.md").read_bytes()
        result = subprocess.run([sys.executable, SCRIPTS / "install-orchestrators.py", "--pm-dir",
                                 self.pm, "--framework-dir", framework], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.pm / "PROJECT.md").read_bytes(), before)


if __name__ == "__main__":
    unittest.main()
