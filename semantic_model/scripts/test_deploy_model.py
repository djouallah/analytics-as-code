"""Offline unit tests for semantic_model/scripts/deploy_model.py (native Semantic Views API + TMSL)."""

from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import deploy_model as dm

WS = "91588e42-0f1c-4e56-bcaa-cbf015b8f312"
LH = "d77983f0-61d2-4d37-b143-f1841f07a3f2"


class SemanticViewPublishTests(unittest.TestCase):
    def test_publish_200_sync(self) -> None:
        calls = []

        def fake_http(method: str, url: str):
            calls.append((method, url))
            body = {
                "semanticModel": {"workspaceId": WS, "id": "b0af5496-096b-4d05-9540-7e5f45e8861d"},
                "warnings": [],
            }
            return 200, {}, json.dumps(body)

        res = dm.publish_semantic_view(WS, LH, "nem view", token="tok", http_request=fake_http)
        self.assertEqual(calls, [(
            "POST",
            f"https://api.fabric.microsoft.com/v1/workspaces/{WS}/lakehouses/{LH}/semanticViews/nem%20view/publish?beta=true",
        )])
        self.assertEqual(res, {"model_id": "b0af5496-096b-4d05-9540-7e5f45e8861d", "warnings": []})

    def test_publish_202_lro_poll(self) -> None:
        responses = [
            (202, {"location": "https://api.fabric.microsoft.com/v1/operations/op-1", "retry-after": "0"}, ""),
            (200, {}, json.dumps({"status": "Running"})),
            (200, {}, json.dumps({"status": "Succeeded"})),
        ]

        def fake_http(method: str, url: str):
            return responses.pop(0)

        res = dm.publish_semantic_view(WS, LH, "nem", token="tok", poll_interval_s=0, http_request=fake_http)
        self.assertEqual(res, {"model_id": None, "warnings": []})

    def test_publish_400_structured_diagnostics(self) -> None:
        diags = {
            "diagnostics": [{
                "code": "OSSIE_COMPILATION_COLUMN_NOT_FOUND",
                "severity": "Error",
                "message": "The relationship endpoint must match exactly one synchronized column.",
                "source": {
                    "path": "ossie.yaml",
                    "semanticPath": "/relationships/1/from_columns/0",
                    "start": {"line": 26},
                },
            }]
        }
        err_body = {
            "errorCode": "SemanticViewCompilationFailed",
            "moreDetails": [{"errorCode": "SemanticViewDiagnostics", "message": json.dumps(diags)}],
        }

        def fake_http(method: str, url: str):
            return 400, {}, json.dumps(err_body)

        with self.assertRaises(RuntimeError) as ctx:
            dm.publish_semantic_view(WS, LH, "nem", token="tok", http_request=fake_http)
        msg = str(ctx.exception)
        self.assertIn("OSSIE_COMPILATION_COLUMN_NOT_FOUND", msg)
        self.assertIn("ossie.yaml, line 26, /relationships/1/from_columns/0", msg)

    def test_publish_400_duplicate_dataset_names(self) -> None:
        err_body = {"errorCode": "DuplicateDatasetNamesInWorkspace", "message": "Duplicate"}

        with self.assertRaises(RuntimeError) as ctx:
            dm.publish_semantic_view(WS, LH, "nem", token="tok", http_request=lambda m, u: (400, {}, json.dumps(err_body)))
        self.assertIn("more than one semantic model named nem", str(ctx.exception))


if __name__ == "__main__":
    unittest.main()
