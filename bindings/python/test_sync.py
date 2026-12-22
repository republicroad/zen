import json
import os.path
import unittest
import glob
import os

import zen

os.environ['__ZEN_MOCK_UTC_TIME'] = '2025-08-19T16:55:02.078Z'

def loader(key):
    with open("../../test-data/" + key, "r") as f:
        return f.read()

def graph_loader(key):
    with open("../../test-data/graphs/" + key, "r") as f:
        return f.read()

def custom_handler(request):
    p1 = request.get_field("prop1")
    return {
        "output": {"sum": p1}
    }


# The test based on unittest module
class ZenEngine(unittest.TestCase):
    def test_decision_using_loader(self):
        engine = zen.ZenEngine({"loader": loader})
        r1 = engine.evaluate("function.json", {"input": 5})
        r2 = engine.evaluate("table.json", {"input": 2})
        r3 = engine.evaluate("table.json", {"input": 12})

        self.assertEqual(r1["result"]["output"], 10)
        self.assertEqual(r2["result"]["output"], 0)
        self.assertEqual(r3["result"]["output"], 10)

    def test_decisions_using_getDecision(self):
        engine = zen.ZenEngine({"loader": loader})

        functionDecision = engine.get_decision("function.json")
        tableDecision = engine.get_decision("table.json")

        r1 = functionDecision.evaluate({"input": 10})
        r2 = tableDecision.evaluate({"input": 5})
        r3 = tableDecision.evaluate({"input": 12})

        self.assertEqual(r1["result"]["output"], 20)
        self.assertEqual(r2["result"]["output"], 0)
        self.assertEqual(r3["result"]["output"], 10)

    def test_create_decisions_from_content(self):
        engine = zen.ZenEngine()
        with open("../../test-data/function.json", "r") as f:
            functionContent = f.read()
        functionDecision = engine.create_decision(functionContent)

        r = functionDecision.evaluate({"input": 15})
        self.assertEqual(r["result"]["output"], 30)

    def test_engine_custom_handler(self):
        engine = zen.ZenEngine({"loader": loader, "customHandler": custom_handler})
        r1 = engine.evaluate("custom.json", {"a": 10})
        r2 = engine.evaluate("custom.json", {"a": 20})
        r3 = engine.evaluate("custom.json", {"a": 30})

        self.assertEqual(r1["result"]["sum"], 20)
        self.assertEqual(r2["result"]["sum"], 30)
        self.assertEqual(r3["result"]["sum"], 40)

    def test_static_loader_config(self):
        with open("../../test-data/table.json", "r") as f:
            table_content = json.loads(f.read())

        engine = zen.ZenEngine({"loader": {"type": "static", "content": {"table.json": table_content}}})
        r1 = engine.evaluate("table.json", {"input": 2})
        r2 = engine.evaluate("table.json", {"input": 12})

        self.assertEqual(r1["result"]["output"], 0)
        self.assertEqual(r2["result"]["output"], 10)
        self.assertRaises(RuntimeError, engine.evaluate, "missing.json", {})

    def test_fs_loader_config(self):
        engine = zen.ZenEngine({"loader": {"type": "fs", "path": "../../test-data"}})
        r1 = engine.evaluate("table.json", {"input": 2})
        r2 = engine.evaluate("table.json", {"input": 12})

        self.assertEqual(r1["result"]["output"], 0)
        self.assertEqual(r2["result"]["output"], 10)

    def test_zip_loader_config(self):
        import io
        import zipfile

        buffer = io.BytesIO()
        with zipfile.ZipFile(buffer, "w", zipfile.ZIP_DEFLATED) as archive:
            with open("../../test-data/table.json", "rb") as f:
                archive.writestr("table.json", f.read())

        engine = zen.ZenEngine({"loader": {"type": "zip", "bytes": buffer.getvalue()}})
        r1 = engine.evaluate("table.json", {"input": 2})
        r2 = engine.evaluate("table.json", {"input": 12})

        self.assertEqual(r1["result"]["output"], 0)
        self.assertEqual(r2["result"]["output"], 10)

    def test_evaluate_batch(self):
        engine = zen.ZenEngine({"loader": {"type": "fs", "path": "../../test-data"}})
        results = engine.evaluate_batch([
            {"key": "table.json", "context": {"input": 12}},
            {"key": "missing.json", "context": {}},
            {"key": "table.json", "context": {"input": 5}},
        ])

        self.assertEqual(len(results), 3)
        self.assertTrue(results[0]["success"])
        self.assertEqual(results[0]["data"]["result"]["output"], 10)
        self.assertFalse(results[1]["success"])
        self.assertIn("error", results[1])
        self.assertTrue(results[2]["success"])
        self.assertEqual(results[2]["data"]["result"]["output"], 0)

    def test_evaluate_batch_empty(self):
        engine = zen.ZenEngine({"loader": loader})
        self.assertEqual(engine.evaluate_batch([]), [])

    def test_evaluate_expression(self):
        result = zen.evaluate_expression("sum(a)", {"a": [1, 2, 3, 4]})
        self.assertEqual(result, 10)

    def test_evaluate_unary_expression(self):
        result = zen.evaluate_unary_expression("'FR', 'ES', 'GB'", {"$": "GB"})
        self.assertEqual(result, True)

    def test_render_template(self):
        result = zen.render_template("{{ a + b }}", {"a": 10, "b": 20})
        self.assertEqual(result, 30)

    def test_sleep_function(self):
        engine = zen.ZenEngine({"loader": loader, "customHandler": custom_handler})

        engine.evaluate("sleep-function.json", {})
        self.assertTrue(True)

    def test_http_function(self):
        engine = zen.ZenEngine({"loader": loader, "customHandler": custom_handler})

        engine.evaluate("http-function.json", {})
        self.assertTrue(True)

    def test_additional_options(self):
        engine = zen.ZenEngine({"loader": loader, "customHandler": custom_handler})

        engine.evaluate("sleep-function.json", {}, {"trace": True})
        self.assertTrue(True)

    def test_evaluate_graphs(self):
        engine = zen.ZenEngine({"loader": graph_loader})
        json_files = glob.glob("../../test-data/graphs/*.json")

        for json_file in json_files:
            with open(json_file, "r") as f:
                json_contents = json.loads(f.read())

            for test_case in json_contents["tests"]:
                key = os.path.basename(json_file)

                engine_response = engine.evaluate(key, test_case["input"])
                decision = engine.get_decision(key)
                decision_response = decision.evaluate(test_case["input"])

                self.assertEqual(engine_response["result"], test_case["output"], key)
                self.assertEqual(decision_response["result"], test_case["output"], key)

    def test_subgraph_content_is_cached_across_requests(self):
        # decisionNode 子图：动态 loader 只在首次被命中（加载→反序列化→编译一次），
        # 之后请求复用编译产物，且 execution_context 仍按请求注入子图 handler
        sub = json.dumps({
            "nodes": [
                {"id": "in", "name": "in", "type": "inputNode", "content": {}},
                {"id": "c", "name": "c", "type": "customNode", "content": {"kind": "UDF", "config": {}}},
                {"id": "out", "name": "out", "type": "outputNode", "content": {}},
            ],
            "edges": [
                {"id": "e1", "sourceId": "in", "targetId": "c"},
                {"id": "e2", "sourceId": "c", "targetId": "out"},
            ],
        })
        top = json.dumps({
            "nodes": [
                {"id": "in", "name": "in", "type": "inputNode", "content": {}},
                {"id": "call", "name": "call", "type": "decisionNode", "content": {"key": "sub.json"}},
                {"id": "out", "name": "out", "type": "outputNode", "content": {}},
            ],
            "edges": [
                {"id": "e1", "sourceId": "in", "targetId": "call"},
                {"id": "e2", "sourceId": "call", "targetId": "out"},
            ],
        })

        loads = []

        def counting_loader(key):
            loads.append(key)
            return sub if key == "sub.json" else top

        seen = []

        def handler(request):
            seen.append(request.execution_context)
            return {"output": {"ok": True}}

        engine = zen.ZenEngine({"loader": counting_loader, "customHandler": handler})
        r1 = engine.evaluate("top.json", {}, execution_context={"tenantId": "t-1"})
        r2 = engine.evaluate("top.json", {}, execution_context={"tenantId": "t-2"})

        self.assertEqual(r1["result"], {"ok": True})
        self.assertEqual(r2["result"], {"ok": True})
        self.assertEqual(sorted(loads), ["sub.json", "top.json"])
        self.assertEqual(seen, [{"tenantId": "t-1"}, {"tenantId": "t-2"}])

    def test_loader_ttl_zero_penetrates_on_every_evaluate(self):
        # loader_ttl_ms=0 → 禁用缓存：每次 evaluate 都穿透 loader
        loads = []

        def counting_loader(key):
            loads.append(key)
            return json.dumps({
                "nodes": [
                    {"id": "in", "name": "in", "type": "inputNode", "content": {}},
                    {"id": "out", "name": "out", "type": "outputNode", "content": {}},
                ],
                "edges": [
                    {"id": "e1", "sourceId": "in", "targetId": "out"},
                ],
            })

        engine = zen.ZenEngine({"loader": counting_loader, "loader_ttl_ms": 0})
        engine.evaluate("top.json", {})
        engine.evaluate("top.json", {})
        self.assertEqual(sorted(loads), ["top.json", "top.json"])

    def test_invalidate_decision_forces_reload(self):
        # invalidate_decision 失效后，下次 evaluate 回源（拿到当时的最新内容）
        loads = []

        def counting_loader(key):
            loads.append(key)
            return json.dumps({
                "nodes": [
                    {"id": "in", "name": "in", "type": "inputNode", "content": {}},
                    {"id": "out", "name": "out", "type": "outputNode", "content": {}},
                ],
                "edges": [
                    {"id": "e1", "sourceId": "in", "targetId": "out"},
                ],
            })

        engine = zen.ZenEngine({"loader": counting_loader})
        engine.evaluate("k.json", {})
        engine.invalidate_decision("k.json")
        engine.evaluate("k.json", {})
        self.assertEqual(sorted(loads), ["k.json", "k.json"])

    def test_refresh_decision_eagerly_reloads_with_cascade(self):
        # refreshDecision 失效 + 立即回源重编译（级联子键）——热路径零穿透
        loads = []

        def counting_loader(key):
            loads.append(key)
            return json.dumps({
                "nodes": [
                    {"id": "in", "name": "in", "type": "inputNode", "content": {}},
                    {"id": "call", "name": "call", "type": "decisionNode", "content": {"key": "sub.json"}},
                    {"id": "out", "name": "out", "type": "outputNode", "content": {}},
                ],
                "edges": [
                    {"id": "e1", "sourceId": "in", "targetId": "call"},
                    {"id": "e2", "sourceId": "call", "targetId": "out"},
                ],
            })

        engine = zen.ZenEngine({"loader": counting_loader})
        engine.refresh_decision("top.json")
        self.assertEqual(sorted(loads), ["sub.json", "top.json"])

        # 预热后：求值零穿透
        engine.evaluate("top.json", {})
        self.assertEqual(len(loads), 2)

if __name__ == '__main__':
    unittest.main()
