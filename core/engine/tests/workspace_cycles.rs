//! 保存时环校验（Workspace::try_set_document）：
//! 图内拓扑环 / 跨文档 decisionNode 引用环在落库前被拒并给出精确环链，
//! 拒绝的文档不落库（旧内容保留）；菱形依赖、悬空 key、policy 文档不受影响。
use serde_json::json;
use std::sync::Arc;
use zen_engine::model::DecisionContent;
use zen_engine::Workspace;

fn graph_from(value: serde_json::Value) -> DecisionContent {
    DecisionContent::Graph(Arc::new(serde_json::from_value(value).unwrap()))
}

fn leaf_graph_value() -> serde_json::Value {
    json!({
        "nodes": [
            { "id": "in", "name": "in", "type": "inputNode", "content": {} },
            { "id": "out", "name": "out", "type": "outputNode", "content": {} }
        ],
        "edges": [ { "id": "e1", "sourceId": "in", "targetId": "out" } ]
    })
}

fn graph_with_decision_value(key: &str) -> serde_json::Value {
    json!({
        "nodes": [
            { "id": "in", "name": "in", "type": "inputNode", "content": {} },
            { "id": "call", "name": "call", "type": "decisionNode", "content": { "key": key } },
            { "id": "out", "name": "out", "type": "outputNode", "content": {} }
        ],
        "edges": [
            { "id": "e1", "sourceId": "in", "targetId": "call" },
            { "id": "e2", "sourceId": "call", "targetId": "out" }
        ]
    })
}

#[test]
fn intra_graph_cycle_is_rejected_and_not_stored() {
    let mut workspace = Workspace::new();
    let doc = graph_from(json!({
        "nodes": [
            { "id": "in", "name": "in", "type": "inputNode", "content": {} },
            { "id": "n1", "name": "n1", "type": "decisionNode", "content": { "key": "helper.json" } },
            { "id": "n2", "name": "n2", "type": "decisionNode", "content": { "key": "helper.json" } },
            { "id": "out", "name": "out", "type": "outputNode", "content": {} }
        ],
        "edges": [
            { "id": "e1", "sourceId": "in", "targetId": "n1" },
            { "id": "e2", "sourceId": "n1", "targetId": "n2" },
            { "id": "e3", "sourceId": "n2", "targetId": "n1" },
            { "id": "e4", "sourceId": "n2", "targetId": "out" }
        ]
    }));

    let err = workspace.try_set_document("g.json", doc).unwrap_err();
    assert!(
        err.to_string().contains("n1 → n2 → n1"),
        "应给出精确节点环链，实际: {err}"
    );
    assert!(
        workspace.get_document("g.json").is_none(),
        "拒绝的文档不应落库"
    );
}

#[test]
fn intra_graph_self_loop_is_rejected() {
    let mut workspace = Workspace::new();
    let doc = graph_from(json!({
        "nodes": [
            { "id": "in", "name": "in", "type": "inputNode", "content": {} },
            { "id": "n1", "name": "n1", "type": "decisionNode", "content": { "key": "helper.json" } },
            { "id": "out", "name": "out", "type": "outputNode", "content": {} }
        ],
        "edges": [
            { "id": "e1", "sourceId": "in", "targetId": "n1" },
            { "id": "e2", "sourceId": "n1", "targetId": "n1" },
            { "id": "e3", "sourceId": "n1", "targetId": "out" }
        ]
    }));

    let err = workspace.try_set_document("g.json", doc).unwrap_err();
    assert!(err.to_string().contains("n1 → n1"), "实际: {err}");
    assert!(workspace.get_document("g.json").is_none());
}

#[test]
fn cross_document_cycle_is_rejected_and_old_content_kept() {
    let mut workspace = Workspace::new();
    workspace
        .try_set_document("a.json", graph_from(leaf_graph_value()))
        .unwrap();
    workspace
        .try_set_document("b.json", graph_from(graph_with_decision_value("a.json")))
        .unwrap();

    // a.json 改为引用 b.json → a → b → a 环，落库前拒绝
    let err = workspace
        .try_set_document("a.json", graph_from(graph_with_decision_value("b.json")))
        .unwrap_err();
    assert!(
        err.to_string().contains("a.json → b.json → a.json"),
        "应给出精确文档环链，实际: {err}"
    );

    // 旧内容仍在（未被半提交）
    let kept = workspace.get_document("a.json").unwrap();
    assert_eq!(
        kept.as_graph().unwrap().nodes.len(),
        2,
        "a.json 应回滚为不引用 b.json 的旧内容"
    );
}

#[test]
fn self_reference_key_is_rejected() {
    let mut workspace = Workspace::new();
    let doc = graph_from(graph_with_decision_value("s.json"));

    let err = workspace.try_set_document("s.json", doc).unwrap_err();
    assert!(err.to_string().contains("s.json → s.json"), "实际: {err}");
    assert!(workspace.get_document("s.json").is_none());
}

#[test]
fn diamond_and_dangling_references_are_allowed() {
    let mut workspace = Workspace::new();
    workspace
        .try_set_document("leaf.json", graph_from(leaf_graph_value()))
        .unwrap();
    workspace
        .try_set_document(
            "d1.json",
            graph_from(graph_with_decision_value("leaf.json")),
        )
        .unwrap();
    workspace
        .try_set_document(
            "d2.json",
            graph_from(graph_with_decision_value("leaf.json")),
        )
        .unwrap();

    // 菱形引用（leaf 被两条路径引用但不成环）+ 悬空 key 均应放行
    let a = json!({
        "nodes": [
            { "id": "in", "name": "in", "type": "inputNode", "content": {} },
            { "id": "c1", "name": "c1", "type": "decisionNode", "content": { "key": "d1.json" } },
            { "id": "c2", "name": "c2", "type": "decisionNode", "content": { "key": "d2.json" } },
            { "id": "c3", "name": "c3", "type": "decisionNode", "content": { "key": "missing.json" } },
            { "id": "out", "name": "out", "type": "outputNode", "content": {} }
        ],
        "edges": [
            { "id": "e1", "sourceId": "in", "targetId": "c1" },
            { "id": "e2", "sourceId": "in", "targetId": "c2" },
            { "id": "e3", "sourceId": "in", "targetId": "c3" },
            { "id": "e4", "sourceId": "c1", "targetId": "out" },
            { "id": "e5", "sourceId": "c2", "targetId": "out" },
            { "id": "e6", "sourceId": "c3", "targetId": "out" }
        ]
    });
    workspace.try_set_document("a.json", graph_from(a)).unwrap();

    assert!(
        workspace.get_document("a.json").is_some(),
        "菱形 + 悬空引用不应被误拒"
    );
}

#[test]
fn policy_document_passes_through() {
    let mut workspace = Workspace::new();
    // 含 "blocks" → DecisionContent::Policy；policy 无 decisionNode 引用，
    // 图内/跨文档两道校验均天然通过，直接落库
    let policy: DecisionContent =
        serde_json::from_value(json!({ "imports": [], "blocks": [] })).unwrap();

    workspace
        .try_set_document("p.policy.json", policy)
        .expect("policy 不应被环校验拦截");

    assert!(workspace.get_document("p.policy.json").is_some());
}
