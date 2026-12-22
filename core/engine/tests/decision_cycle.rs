//! 跨文档 decisionNode 环检测：祖先链上的重复 key 立即报
//! `Circular decision reference: a → b → a`（替代烧满 max_depth 的
//! "Depth limit exceeded"）；菱形依赖（非环）不受影响。
use serde_json::json;
use std::ops::Deref;
use std::sync::Arc;
use zen_engine::loader::MemoryLoader;
use zen_engine::model::GraphContent;
use zen_engine::Decision;

fn graph_with_decision(key: &str) -> Arc<GraphContent> {
    Arc::new(
        serde_json::from_value::<GraphContent>(json!({
            "nodes": [
                { "id": "in", "name": "in", "type": "inputNode", "content": {} },
                { "id": "call", "name": "call", "type": "decisionNode", "content": { "key": key } },
                { "id": "out", "name": "out", "type": "outputNode", "content": {} }
            ],
            "edges": [
                { "id": "e1", "sourceId": "in", "targetId": "call" },
                { "id": "e2", "sourceId": "call", "targetId": "out" }
            ]
        }))
        .unwrap(),
    )
}

fn leaf_graph() -> Arc<GraphContent> {
    Arc::new(
        serde_json::from_value::<GraphContent>(json!({
            "nodes": [
                { "id": "in", "name": "in", "type": "inputNode", "content": {} },
                { "id": "out", "name": "out", "type": "outputNode", "content": {} }
            ],
            "edges": [
                { "id": "e1", "sourceId": "in", "targetId": "out" }
            ]
        }))
        .unwrap(),
    )
}

#[tokio::test]
#[cfg_attr(miri, ignore)]
async fn cross_document_decision_cycle_is_rejected_with_precise_error() {
    let loader = Arc::new(MemoryLoader::default());
    let a = graph_with_decision("b.json");
    let b = graph_with_decision("a.json");
    loader.add("a.json", a.clone());
    loader.add("b.json", b);

    let decision = Decision::from(a).with_loader(loader);
    let err = decision.evaluate(json!({}).into()).await.unwrap_err();

    let message = err.deref().to_string();
    assert!(
        message.contains("Circular decision reference: b.json → a.json → b.json"),
        "应给出精确环链，实际: {message}"
    );
}

#[tokio::test]
#[cfg_attr(miri, ignore)]
async fn decision_self_invoke_is_rejected_with_precise_error() {
    let loader = Arc::new(MemoryLoader::default());
    let looped = graph_with_decision("s.json");
    loader.add("s.json", looped.clone());

    let decision = Decision::from(looped).with_loader(loader);
    let err = decision.evaluate(json!({}).into()).await.unwrap_err();

    let message = err.deref().to_string();
    assert!(
        message.contains("Circular decision reference: s.json → s.json"),
        "应给出精确环链，实际: {message}"
    );
}

#[tokio::test]
#[cfg_attr(miri, ignore)]
async fn diamond_reference_is_not_a_false_positive() {
    let loader = Arc::new(MemoryLoader::default());
    // a → d1 → leaf、a → d2 → leaf：leaf 被两条路径引用，但每条祖先链互不包含
    loader.add("leaf.json", leaf_graph());
    loader.add("d1.json", graph_with_decision("leaf.json"));
    loader.add("d2.json", graph_with_decision("leaf.json"));
    let a: Arc<GraphContent> = Arc::new(
        serde_json::from_value::<GraphContent>(json!({
            "nodes": [
                { "id": "in", "name": "in", "type": "inputNode", "content": {} },
                { "id": "c1", "name": "c1", "type": "decisionNode", "content": { "key": "d1.json" } },
                { "id": "c2", "name": "c2", "type": "decisionNode", "content": { "key": "d2.json" } },
                { "id": "out", "name": "out", "type": "outputNode", "content": {} }
            ],
            "edges": [
                { "id": "e1", "sourceId": "in", "targetId": "c1" },
                { "id": "e2", "sourceId": "in", "targetId": "c2" },
                { "id": "e3", "sourceId": "c1", "targetId": "out" },
                { "id": "e4", "sourceId": "c2", "targetId": "out" }
            ]
        }))
        .unwrap(),
    );

    let decision = Decision::from(a).with_loader(loader);
    let response = decision.evaluate(json!({}).into()).await.unwrap();
    assert_eq!(response.result, json!({}).into());
}

#[tokio::test]
#[cfg_attr(miri, ignore)]
async fn zen_module_cycle_is_detected_across_the_sandbox() {
    // 经 function 的 zen 模块递归调用（JS → Rust 回调换图）：
    // 祖先链穿进沙箱，zen.evaluate 的重复 key 在调用点报精确环链
    let source =
        "import { evaluate } from 'zen';\nexport const handler = async (input) => await evaluate('loop.json', input);";
    let looped: Arc<GraphContent> = Arc::new(
        serde_json::from_value::<GraphContent>(json!({
            "nodes": [
                { "id": "in", "name": "in", "type": "inputNode", "content": {} },
                { "id": "fn", "name": "fn", "type": "functionNode", "content": { "source": source } },
                { "id": "out", "name": "out", "type": "outputNode", "content": {} }
            ],
            "edges": [
                { "id": "e1", "sourceId": "in", "targetId": "fn" },
                { "id": "e2", "sourceId": "fn", "targetId": "out" }
            ]
        }))
        .unwrap(),
    );
    let loader = Arc::new(MemoryLoader::default());
    loader.add("loop.json", looped.clone());

    let decision = Decision::from(looped).with_loader(loader);
    let err = decision.evaluate(json!({}).into()).await.unwrap_err();

    assert!(
        err.deref()
            .to_string()
            .contains("Circular decision reference: loop.json → loop.json"),
        "实际: {}",
        err.deref()
    );
}
