//! decisionNode 子图内容缓存回归测试：
//! 子规则图经 CachedLoader 只做一次「加载 → 反序列化 → 编译」，
//! 后续请求复用编译产物（Arc<GraphContent>），同时每次请求的
//! execution_context 仍按请求注入子图节点。
use serde_json::json;
use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use zen_engine::loader::{
    CachedLoader, DecisionLoader, DynamicLoader, LoaderResponse, MemoryLoader,
};
use zen_engine::model::DecisionContent;
use zen_engine::nodes::custom::{CustomNodeAdapter, CustomNodeRequest};
use zen_engine::nodes::{NodeError, NodeResponse, NodeResult};
use zen_engine::{DecisionEngine, EvaluationOptions, EvaluationRequest};

/// 统计穿透到内层 loader 的次数（CachedLoader 命中时不应到达这里）
#[derive(Debug)]
struct CountingLoader {
    inner: MemoryLoader,
    loads: AtomicUsize,
}

impl DecisionLoader for CountingLoader {
    fn load<'a>(
        &'a self,
        key: &'a str,
    ) -> Pin<Box<dyn Future<Output = LoaderResponse> + 'a + Send>> {
        self.loads.fetch_add(1, Ordering::SeqCst);
        self.inner.load(key)
    }
}

/// Variable 非 Send（Lrc/RefCell）——捕获面转存 serde Value
#[derive(Debug)]
struct RecordingAdapter {
    seen: Arc<Mutex<Vec<serde_json::Value>>>,
}

impl CustomNodeAdapter for RecordingAdapter {
    fn handle(
        &self,
        request: CustomNodeRequest,
    ) -> Pin<Box<dyn Future<Output = NodeResult> + '_>> {
        let seen = self.seen.clone();
        Box::pin(async move {
            seen.lock().unwrap().push(
                request
                    .execution_context
                    .map(|v| v.to_value())
                    .unwrap_or(serde_json::Value::Null),
            );

            Ok(NodeResponse {
                output: json!({ "ok": true }).into(),
                trace_data: None,
            })
        })
    }
}

fn sub_graph() -> serde_json::Value {
    json!({
        "nodes": [
            { "id": "in", "name": "in", "type": "inputNode", "content": {} },
            { "id": "c", "name": "c", "type": "customNode", "content": { "kind": "UDF", "config": {} } },
            { "id": "out", "name": "out", "type": "outputNode", "content": {} }
        ],
        "edges": [
            { "id": "e1", "sourceId": "in", "targetId": "c" },
            { "id": "e2", "sourceId": "c", "targetId": "out" }
        ]
    })
}

fn top_graph() -> serde_json::Value {
    json!({
        "nodes": [
            { "id": "in", "name": "in", "type": "inputNode", "content": {} },
            { "id": "call", "name": "call", "type": "decisionNode", "content": { "key": "sub" } },
            { "id": "out", "name": "out", "type": "outputNode", "content": {} }
        ],
        "edges": [
            { "id": "e1", "sourceId": "in", "targetId": "call" },
            { "id": "e2", "sourceId": "call", "targetId": "out" }
        ]
    })
}

#[tokio::test]
#[cfg_attr(miri, ignore)]
async fn subgraph_is_loaded_and_compiled_once_across_requests() {
    let counting = Arc::new(CountingLoader {
        inner: MemoryLoader::default(),
        loads: AtomicUsize::new(0),
    });

    let sub_content: DecisionContent = serde_json::from_value(sub_graph()).unwrap();
    let top_content: DecisionContent = serde_json::from_value(top_graph()).unwrap();
    counting.inner.add("sub", sub_content);
    counting.inner.add("top", top_content);

    let seen = Arc::new(Mutex::new(Vec::new()));
    let engine = DecisionEngine::new(
        Arc::new(CachedLoader::from(counting.clone() as DynamicLoader)),
        Arc::new(RecordingAdapter { seen: seen.clone() }),
    );

    let request = |tenant: &str| EvaluationRequest {
        input: json!({}).into(),
        options: EvaluationOptions::default(),
        execution_context: Some(json!({ "tenantId": tenant }).into()),
    };

    let first = engine
        .evaluate_with_request("top", request("t-1"))
        .await
        .unwrap();
    let second = engine
        .evaluate_with_request("top", request("t-2"))
        .await
        .unwrap();

    // top + sub 各自只穿透到内层 loader 一次；第二次请求全部命中 CachedLoader
    assert_eq!(
        counting.loads.load(Ordering::SeqCst),
        2,
        "每个决策只应加载一次"
    );
    // 编译产物跨请求复用的同时，每次请求的 execution_context 仍按请求注入子图
    assert_eq!(
        seen.lock().unwrap().clone(),
        vec![json!({ "tenantId": "t-1" }), json!({ "tenantId": "t-2" })]
    );
    assert_eq!(first.result, json!({ "ok": true }).into());
    assert_eq!(second.result, json!({ "ok": true }).into());
}
