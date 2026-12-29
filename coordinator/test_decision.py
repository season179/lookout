import json
import subprocess
import unittest
from unittest.mock import patch

import decision


def reply(choice="hold", confidence=0.93):
    return {"model": "drex-max-v2.5", "answers": {"delivery": {
        "type": "choice", "choice": choice, "confidence": confidence,
    }}}


class Decisions(unittest.TestCase):
    @patch("decision._request", return_value=reply())
    def test_resolved_issues_get_the_full_context_check(self, request):
        for text in ("42 passed, 0 failed.", "Review complete: no blockers, no unresolved issues.",
                     "Fixed the failed migration test. Suite green."):
            self.assertEqual(decision.assess(text)["action"], "hold")
            request.assert_called_with(text)
        self.assertEqual(decision.assess("0 failed, still blocked on approval")["action"], "alert")
        self.assertEqual(request.call_count, 3)

    @patch("decision._request", side_effect=AssertionError("must avoid remote call"))
    def test_immediate(self, _):
        for text in (None, "", " ", "A" * 6001, "P1 Reproducible bug", "Tests failed",
                     "Still running.", "Blocked on access", "Needs approval"):
            self.assertEqual(decision.assess(text)["action"], "alert")

    def test_uncertainty(self):
        for value in [{}, None, [], reply("unknown"), reply("alert"), reply(confidence=.74),
                      reply(confidence=True), reply(confidence=1.1), reply(confidence=float("nan")),
                      {**reply(), "model": "different"}]:
            with patch("decision._request", return_value=value):
                self.assertEqual(decision.assess("Ready")["action"], "alert")
        for error in (subprocess.TimeoutExpired("test", 4), OSError("secret"), ValueError()):
            with patch("decision._request", side_effect=error):
                result = decision.assess("Ready")
                self.assertNotIn("secret", str(result))
                self.assertEqual((result["action"], result["source"]), ("alert", "fallback"))

    @patch("decision._key", return_value="fixture-key")
    @patch("decision.subprocess.run")
    def test_contract(self, run, _):
        run.return_value.stdout = json.dumps(reply()).encode()
        result = decision.assess("All 42 checks passed.")
        self.assertEqual((result["action"], result["source"]), ("hold", "drex"))
        self.assertNotIn("fixture-key", str(run.call_args.args))
        self.assertNotIn("fixture-key", str(result))
        body = json.loads(run.call_args.kwargs["input"])
        self.assertEqual(body["model"], "drex-max-v2.5")
        self.assertEqual(json.loads(body["state"])["report"], "All 42 checks passed.")
