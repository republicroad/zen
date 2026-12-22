use ahash::{HashMap, HashMapExt};
use std::collections::HashSet;
use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, RwLock};
use std::time::{Duration, Instant};

use crate::loader::{DecisionLoader, DynamicLoader, LoaderError, LoaderResponse};
use crate::model::DecisionContent;

#[derive(Debug, Clone)]
struct CachedEntry {
    content: Arc<DecisionContent>,
    inserted_at: Instant,
}

#[derive(Debug)]
pub struct CachedLoader {
    loader: DynamicLoader,
    /// 写后过期时长。None = 永久缓存（缺省，现状语义）；
    /// Some(ZERO) = 禁用缓存（每次 load 穿透内层）。
    ttl: Option<Duration>,
    cache: RwLock<HashMap<String, CachedEntry>>,
}

impl From<DynamicLoader> for CachedLoader {
    fn from(value: DynamicLoader) -> Self {
        Self {
            loader: value,
            ttl: None,
            cache: RwLock::new(HashMap::new()),
        }
    }
}

impl CachedLoader {
    /// 带 TTL 构造：条目写入后超过 `ttl` 即视为过期，下次 load 回源重编译。
    /// `Duration::ZERO` = 禁用缓存（每次穿透）；不调用本方法 = 永久缓存（现状语义）。
    pub fn with_ttl(loader: DynamicLoader, ttl: Duration) -> Self {
        Self {
            loader,
            ttl: Some(ttl),
            cache: RwLock::new(HashMap::new()),
        }
    }

    /// 手动失效单条（下次 load 回源重编译）。返回该 key 是否存在缓存条目。
    pub fn invalidate(&self, key: &str) -> bool {
        self.cache
            .write()
            .map(|mut cache| cache.remove(key).is_some())
            .unwrap_or(false)
    }

    /// 手动失效全部。返回清除的条目数。
    pub fn invalidate_all(&self) -> usize {
        self.cache
            .write()
            .map(|mut cache| {
                let count = cache.len();
                cache.clear();
                count
            })
            .unwrap_or(0)
    }

    /// 预热式刷新：失效 + 回源重编译，并**级联**刷新该图 decisionNode
    /// 引用的全部子键（visited 集合保证环安全）。管理面触发时调用，
    /// 把回源成本付在触发时刻而非业务请求。
    pub async fn refresh(&self, key: &str) -> LoaderResponse {
        let mut queue = vec![key.to_string()];
        let mut visited: HashSet<String> = HashSet::new();
        let mut refreshed: Option<Arc<DecisionContent>> = None;

        while let Some(current) = queue.pop() {
            if !visited.insert(current.clone()) {
                continue;
            }

            let loaded = self.loader.load(&current).await?;
            let prepared_content = prepared(&self.loader, loaded).await;

            if let Some(graph) = prepared_content.as_graph() {
                for node in &graph.nodes {
                    if let zen_types::decision::DecisionNodeKind::DecisionNode { content } =
                        &node.kind
                    {
                        let child = content.key.to_string();
                        if !visited.contains(&child) {
                            queue.push(child);
                        }
                    }
                }
            }

            if let Ok(mut cache) = self.cache.write() {
                cache.insert(
                    current.clone(),
                    CachedEntry {
                        inserted_at: Instant::now(),
                        content: prepared_content.clone(),
                    },
                );
            }
            if current == key {
                refreshed = Some(prepared_content);
            }
        }

        refreshed.ok_or_else(|| LoaderError::NotFound(key.to_string()).into())
    }
}

fn compiled(content: Arc<DecisionContent>) -> Arc<DecisionContent> {
    let DecisionContent::Graph(graph) = content.as_ref() else {
        return content;
    };
    if graph.compiled_cache.is_some() {
        return content;
    }

    let mut owned = (**graph).clone();
    owned.compile();
    Arc::new(DecisionContent::Graph(Arc::new(owned)))
}

async fn prepared(loader: &DynamicLoader, content: Arc<DecisionContent>) -> Arc<DecisionContent> {
    let DecisionContent::Graph(graph) = content.as_ref() else {
        return content;
    };
    if graph.compiled_cache.is_some() && graph.resolved_schemas.is_some() {
        return content;
    }

    let mut owned = (**graph).clone();
    owned.compile();
    let _ = owned.resolve_schemas(loader).await;
    Arc::new(DecisionContent::Graph(Arc::new(owned)))
}

impl DecisionLoader for CachedLoader {
    fn load<'a>(
        &'a self,
        key: &'a str,
    ) -> Pin<Box<dyn Future<Output = LoaderResponse> + 'a + Send>> {
        Box::pin(async move {
            let cached = self
                .cache
                .read()
                .ok()
                .and_then(|cache| cache.get(key).cloned());
            let fresh = match (&self.ttl, &cached) {
                (Some(ttl), Some(entry)) => entry.inserted_at.elapsed() < *ttl,
                (Some(_), None) | (None, None) => false,
                (None, Some(_)) => true,
            };
            if fresh {
                return Ok(cached.expect("fresh implies entry").content);
            }

            let loaded = self.loader.load(key).await?;
            let decision_content = prepared(&self.loader, loaded).await;
            if let Ok(mut cache) = self.cache.write() {
                cache.insert(
                    key.to_string(),
                    CachedEntry {
                        inserted_at: Instant::now(),
                        content: decision_content.clone(),
                    },
                );
            }
            Ok(decision_content)
        })
    }

    fn keys(&self) -> Option<Vec<Arc<str>>> {
        self.loader.keys()
    }

    fn load_sync(&self, key: &str) -> Option<LoaderResponse> {
        let cached = self
            .cache
            .read()
            .ok()
            .and_then(|cache| cache.get(key).cloned());
        let fresh = match (&self.ttl, &cached) {
            (Some(ttl), Some(entry)) => entry.inserted_at.elapsed() < *ttl,
            (Some(_), None) | (None, None) => false,
            (None, Some(_)) => true,
        };
        if fresh {
            return Some(Ok(cached.expect("fresh implies entry").content));
        }

        let response = self.loader.load_sync(key)?.map(compiled);
        if let Ok(content) = &response {
            if let Ok(mut cache) = self.cache.write() {
                cache.insert(
                    key.to_string(),
                    CachedEntry {
                        inserted_at: Instant::now(),
                        content: content.clone(),
                    },
                );
            }
        }
        Some(response)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::loader::MemoryLoader;
    use crate::model::DecisionContent;
    use std::sync::atomic::{AtomicUsize, Ordering};

    #[derive(Debug, Default)]
    struct CountingLoader {
        inner: MemoryLoader,
        sync_loads: AtomicUsize,
    }

    impl DecisionLoader for CountingLoader {
        fn load<'a>(
            &'a self,
            key: &'a str,
        ) -> Pin<Box<dyn Future<Output = LoaderResponse> + 'a + Send>> {
            self.inner.load(key)
        }

        fn load_sync(&self, key: &str) -> Option<LoaderResponse> {
            self.sync_loads.fetch_add(1, Ordering::SeqCst);
            self.inner.load_sync(key)
        }
    }

    #[test]
    fn load_sync_uses_cache_and_hits_inner_once() {
        let counting = Arc::new(CountingLoader::default());
        counting.inner.add("graph.json", DecisionContent::default());
        let cached = CachedLoader::from(counting.clone() as DynamicLoader);

        let first = cached.load_sync("graph.json").unwrap().unwrap();
        let second = cached.load_sync("graph.json").unwrap().unwrap();

        assert!(Arc::ptr_eq(&first, &second));
        assert_eq!(counting.sync_loads.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn delegates_keys_and_load_sync_to_inner_loader() {
        let memory_loader = MemoryLoader::default();
        memory_loader.add("graph.json", DecisionContent::default());

        let cached = CachedLoader::from(Arc::new(memory_loader) as DynamicLoader);

        let keys = cached.keys().unwrap();
        assert_eq!(keys, vec![Arc::from("graph.json")]);

        let content = cached.load_sync("graph.json").unwrap().unwrap();
        assert!(content.as_graph().is_some());

        assert!(cached.load_sync("missing.json").unwrap().is_err());
    }

    /// 异步计数 loader：穿透一次计一次
    #[derive(Debug, Default)]
    struct AsyncCountingLoader {
        inner: MemoryLoader,
        loads: std::sync::atomic::AtomicUsize,
    }

    impl DecisionLoader for AsyncCountingLoader {
        fn load<'a>(
            &'a self,
            key: &'a str,
        ) -> Pin<Box<dyn Future<Output = LoaderResponse> + 'a + Send>> {
            use std::sync::atomic::Ordering;
            self.loads.fetch_add(1, Ordering::SeqCst);
            self.inner.load(key)
        }
    }

    fn counting_pair() -> (Arc<AsyncCountingLoader>, CachedLoader) {
        let counting = Arc::new(AsyncCountingLoader::default());
        counting.inner.add("k", DecisionContent::default());
        let cached = CachedLoader::from(counting.clone() as DynamicLoader);
        (counting, cached)
    }

    #[tokio::test]
    async fn invalidate_forces_next_load_through_inner() {
        let (counting, cached) = counting_pair();

        cached.load("k").await.unwrap();
        cached.load("k").await.unwrap();
        assert_eq!(counting.loads.load(Ordering::SeqCst), 1);

        assert!(cached.invalidate("k"), "invalidate 应报告条目存在");
        cached.load("k").await.unwrap();
        assert_eq!(counting.loads.load(Ordering::SeqCst), 2);
    }

    #[tokio::test]
    async fn invalidate_all_clears_every_entry() {
        let counting = Arc::new(AsyncCountingLoader::default());
        counting.inner.add("a", DecisionContent::default());
        counting.inner.add("b", DecisionContent::default());
        let cached = CachedLoader::from(counting.clone() as DynamicLoader);

        cached.load("a").await.unwrap();
        cached.load("b").await.unwrap();
        assert_eq!(cached.invalidate_all(), 2);

        cached.load("a").await.unwrap();
        assert_eq!(counting.loads.load(Ordering::SeqCst), 3);
    }

    #[tokio::test]
    async fn ttl_zero_penetrates_on_every_load() {
        let counting = Arc::new(AsyncCountingLoader::default());
        counting.inner.add("k", DecisionContent::default());
        let cached = CachedLoader::with_ttl(counting.clone() as DynamicLoader, Duration::ZERO);

        cached.load("k").await.unwrap();
        cached.load("k").await.unwrap();
        assert_eq!(
            counting.loads.load(Ordering::SeqCst),
            2,
            "TTL=0 应禁用缓存，每次穿透"
        );
    }

    #[tokio::test]
    async fn without_ttl_hits_inner_once() {
        let (counting, cached) = counting_pair();

        cached.load("k").await.unwrap();
        cached.load("k").await.unwrap();
        assert_eq!(
            counting.loads.load(Ordering::SeqCst),
            1,
            "无 TTL（缺省）应命中一次后走缓存"
        );
    }

    #[tokio::test]
    async fn refresh_cascades_to_decision_children_and_penetrates_on_each_refresh() {
        use serde_json::json;

        let counting = Arc::new(AsyncCountingLoader::default());
        let sub: DecisionContent = serde_json::from_value(json!({
            "nodes": [
                { "id": "in", "name": "in", "type": "inputNode", "content": {} },
                { "id": "out", "name": "out", "type": "outputNode", "content": {} }
            ],
            "edges": [
                { "id": "e1", "sourceId": "in", "targetId": "out" }
            ]
        }))
        .unwrap();
        let top: DecisionContent = serde_json::from_value(json!({
            "nodes": [
                { "id": "in", "name": "in", "type": "inputNode", "content": {} },
                { "id": "call", "name": "call", "type": "decisionNode", "content": { "key": "sub.json" } },
                { "id": "out", "name": "out", "type": "outputNode", "content": {} }
            ],
            "edges": [
                { "id": "e1", "sourceId": "in", "targetId": "call" },
                { "id": "e2", "sourceId": "call", "targetId": "out" }
            ]
        }))
        .unwrap();
        counting.inner.add("sub.json", sub);
        counting.inner.add("top.json", top);
        let cached = CachedLoader::from(counting.clone() as DynamicLoader);

        cached.refresh("top.json").await.unwrap();
        assert_eq!(
            counting.loads.load(Ordering::SeqCst),
            2,
            "refresh 穿透 top + 子图各一次"
        );

        // 普通 load 命中缓存，不再穿透
        cached.load("top.json").await.unwrap();
        assert_eq!(counting.loads.load(Ordering::SeqCst), 2);

        // 再次 refresh 仍穿透（强制语义），环安全（无环图恰好各一次）
        cached.refresh("top.json").await.unwrap();
        assert_eq!(counting.loads.load(Ordering::SeqCst), 4);
    }
}
