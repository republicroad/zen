pub(crate) mod affected;
pub(crate) mod db;
pub mod document_dependencies;
pub(crate) mod editor;
pub(crate) mod graph;
pub(crate) mod paths;
pub(crate) mod reads;
pub(crate) mod search;
pub(crate) mod slot;
pub(crate) mod types;

use std::fmt;
use std::sync::Arc;

use ahash::{HashMap, HashSet};

use crate::model::{DecisionContent, GraphContent};
use crate::policy::evaluator::EvalArtifact;
use crate::policy::raw::PolicyDocument;
use db::Db;
use zen_expression::variable::VariableType;

pub use graph::{
    FunctionResolutionRequest, FunctionTypeResolver, GraphAnalysis, GraphNodeAnalysis,
    GraphSignature, GraphTraceMap,
};
pub use slot::{CursorScope, ExpressionFacts, SlotResponse};
pub use types::{
    BlockExecution, BlockRef, BlockTrace, Completion, ConditionTrace, ConditionalSchema, Cursor,
    CursorTarget, DecisionTableExtras, DependencyNode, Diagnostic, DiagnosticCode,
    DiagnosticLocation, Dictionary, DictionaryEntryInfo, DiscriminantVariant, DiscriminatedUnion,
    EngineEdit, Entity, EntityField, EvaluateRequest, EvaluationError, EvaluationResult,
    ExpressionKind, FieldOrigin, GuardedProperty, InputProperty, InputValidationError,
    InspectResult, OutputProperty, PathEdit, PrepareRename, PropertyKind, ReferenceKind,
    ReferenceSite, RenameTarget, SchemaFieldKind, SchemaGroup, ScopeRequest, SearchHit,
    SearchHitKind, Severity, SlotRole, Span, Trace, WriteConflict, WriteTrace,
};

use types::Global;

/// 保存时环校验失败：携带闭合环链（首尾相同，形如 `a → b → a`）。
#[derive(Debug)]
pub struct CycleChain {
    pub chain: Vec<Arc<str>>,
}

impl fmt::Display for CycleChain {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "Circular decision reference: {}", self.chain.join(" → "))
    }
}

pub struct Workspace {
    db: Db,
}

impl Workspace {
    pub fn new() -> Self {
        Self { db: Db::new() }
    }

    pub fn set_document(&mut self, path: impl Into<Arc<str>>, document: DecisionContent) {
        self.db.set_document(path.into(), Arc::new(document));
    }

    pub fn set_document_arc(&mut self, path: impl Into<Arc<str>>, document: Arc<DecisionContent>) {
        self.db.set_document(path.into(), document);
    }

    /// 校验式保存：落库前拒绝会成环的文档，Err 携带精确环链且不落库。
    /// ① 图内拓扑环——仅对 GraphContent 生效（policy 无 nodes/edges 结构）；
    /// ② 跨文档 decisionNode 引用环——Signature 边试算（落新边 → 查回到自身 → 回滚）。
    /// policy 的依赖只有 Import 边、无 Signature 边，两道校验天然通过，直接落库。
    pub fn try_set_document(
        &mut self,
        path: impl Into<Arc<str>>,
        document: DecisionContent,
    ) -> Result<(), CycleChain> {
        let path = path.into();

        if let DecisionContent::Graph(graph) = &document {
            if let Some(chain) = intra_graph_cycle(graph) {
                return Err(CycleChain { chain });
            }
        }

        if let Some(chain) = self
            .db
            .document_dependencies_mut()
            .would_cycle_after_set(&path, &document)
        {
            return Err(CycleChain { chain });
        }

        self.db.set_document(path, Arc::new(document));
        Ok(())
    }

    pub fn set_policy(&mut self, path: impl Into<Arc<str>>, document: PolicyDocument) {
        self.db.set_policy(path.into(), Arc::new(document));
    }

    pub fn set_policy_arc(&mut self, path: impl Into<Arc<str>>, document: Arc<PolicyDocument>) {
        self.db.set_policy(path.into(), document);
    }

    pub fn remove_path(&mut self, path: &str) -> bool {
        self.db.remove_document(path)
    }

    pub fn paths(&self) -> Vec<Arc<str>> {
        self.db.document_paths()
    }

    pub fn get_document(&self, path: &str) -> Option<Arc<DecisionContent>> {
        self.db.raw_document(path)
    }

    pub fn get_policy(&self, path: &str) -> Option<Arc<PolicyDocument>> {
        self.db.raw_policy(path)
    }

    pub fn is_graph(&self, path: &str) -> bool {
        self.db.is_graph(path)
    }

    pub fn evaluate(&self, req: &EvaluateRequest) -> Result<EvaluationResult, EvaluationError> {
        self.db.evaluate(req)
    }

    pub fn enhance_trace(
        &self,
        req: &EvaluateRequest,
    ) -> Result<EvaluationResult, EvaluationError> {
        self.db.enhance_trace(req)
    }

    pub fn enhance_graph_trace(
        &self,
        document: &Arc<str>,
        trace: &GraphTraceMap,
    ) -> Result<Trace, EvaluationError> {
        self.db.enhance_graph_trace(document, trace)
    }

    pub(crate) fn eval_artifact(&self, policy: &str) -> Arc<EvalArtifact> {
        self.db.eval_artifact(policy)
    }

    pub fn entities(&self, req: &ScopeRequest) -> Vec<Entity> {
        if self.db.is_graph(&req.policy_path) {
            return Vec::new();
        }
        self.db.entities(req)
    }

    pub fn globals(&self, req: &ScopeRequest) -> Vec<Global> {
        if self.db.is_graph(&req.policy_path) {
            return Vec::new();
        }
        self.db.globals(req)
    }

    pub fn dictionaries(&self, req: &ScopeRequest) -> Vec<Dictionary> {
        self.db.dictionaries(req)
    }

    pub fn inputs(&self, req: &ScopeRequest) -> Vec<InputProperty> {
        self.db.inputs(req)
    }

    pub fn outputs(&self, req: &ScopeRequest) -> Vec<OutputProperty> {
        self.db.outputs(req)
    }

    pub fn conditional_schema(&self, req: &ScopeRequest) -> ConditionalSchema {
        self.db.conditional_schema(req)
    }

    pub fn component_members(&self, policy: &str) -> Vec<Arc<str>> {
        self.db.component_members(policy)
    }

    pub fn cross_component_write_conflicts(&self) -> Vec<WriteConflict> {
        self.db.cross_component_write_conflicts()
    }

    pub fn diagnostics(&self, path: &str) -> Vec<Diagnostic> {
        let path_arc: Arc<str> = Arc::from(path);
        (*self.db.policy_diagnostics(&path_arc)).clone()
    }

    pub fn all_diagnostics(&self) -> Vec<Diagnostic> {
        self.db.all_diagnostics()
    }

    pub fn changes_since(&self, cursor: u64) -> (u64, Vec<Arc<str>>) {
        self.db.changes_since(cursor)
    }

    pub fn document_uses(&self, path: &str) -> Vec<document_dependencies::Dependency> {
        self.db.document_dependencies().uses(path).to_vec()
    }

    pub fn document_used_by(&self, path: &str) -> Vec<document_dependencies::Dependency> {
        self.db.document_dependencies().used_by(path)
    }

    pub(crate) fn imports(&self, importer: &str, policy: &str) -> bool {
        self.db.unit(importer).members.contains(policy)
    }

    pub(crate) fn evaluation_diagnostics(&self, entry: &str) -> Vec<Diagnostic> {
        self.db.evaluation_diagnostics(&Arc::from(entry))
    }

    pub fn set_function_resolver(
        &mut self,
        resolver: impl Fn(&str, &VariableType) -> Option<String> + 'static,
    ) {
        self.db.set_function_resolver(Some(Box::new(resolver)));
    }

    pub fn function_resolution_requests(&self) -> Vec<FunctionResolutionRequest> {
        self.db.function_resolution_requests()
    }

    pub fn set_function_type(&self, source: &str, input: &VariableType, ts_type: Option<&str>) {
        self.db.set_function_type(source, input, ts_type);
    }

    pub fn graph_analysis(&self, path: &str) -> Option<Arc<GraphAnalysis>> {
        let path_arc: Arc<str> = Arc::from(path);
        self.db.graph_analysis(&path_arc)
    }

    pub fn unchecked_nodes(&self, path: &str) -> Vec<Arc<str>> {
        self.db.graph_unchecked_nodes(path)
    }

    pub fn inspect(&self, cursor: &Cursor) -> Option<InspectResult> {
        self.db.inspect(cursor)
    }

    pub fn completions(&self, cursor: &Cursor) -> Vec<Completion> {
        self.db.completions(cursor)
    }

    pub fn cursor_scope(&self, cursor: &Cursor) -> Option<CursorScope> {
        self.db.cursor_scope(cursor)
    }

    pub fn slot(&self, cursor: &Cursor, text: &str) -> Option<SlotResponse> {
        self.db.slot(cursor, text)
    }

    pub fn facts(&self, policy_path: &str) -> Vec<ExpressionFacts> {
        self.db.facts(policy_path)
    }

    pub fn prepare_rename(&self, cursor: &Cursor) -> Option<PrepareRename> {
        self.db.prepare_rename(cursor)
    }

    pub fn rename(&self, target: &RenameTarget, new_name: &str) -> Vec<EngineEdit> {
        self.db.rename(target, new_name)
    }

    pub fn move_paths(&self, moves: &[(Arc<str>, Arc<str>)]) -> Vec<PathEdit> {
        self.db.move_paths(moves)
    }

    pub fn references(&self, target: &RenameTarget) -> Vec<ReferenceSite> {
        self.db.references(target)
    }

    pub fn rename_from(
        &self,
        target: &RenameTarget,
        new_name: &str,
        origin: Option<&str>,
    ) -> Vec<EngineEdit> {
        self.db.rename_from(target, new_name, origin)
    }

    pub fn references_from(
        &self,
        target: &RenameTarget,
        origin: Option<&str>,
    ) -> Vec<ReferenceSite> {
        self.db.references_from(target, origin)
    }

    pub fn search(&self, query: &str, limit: Option<u32>) -> Vec<SearchHit> {
        self.db.search(query, limit)
    }

    pub fn input_skeleton(&self, req: &ScopeRequest) -> serde_json::Value {
        self.db.input_skeleton(req)
    }

    pub fn dependencies(&self, target: &str) -> DependencyNode {
        self.db.dependencies(target, None)
    }

    pub fn dependencies_scoped(&self, target: &str, document: Option<&str>) -> DependencyNode {
        if let Some(doc) = document {
            if self.db.is_graph(doc) {
                let doc_arc: Arc<str> = Arc::from(doc);
                return self.db.graph_dependencies(&doc_arc, target);
            }
        }
        self.db.dependencies(target, document)
    }
}

impl Default for Workspace {
    fn default() -> Self {
        Self::new()
    }
}

/// 图内环检测（迭代 DFS，深图不递归爆栈）：
/// visiting（灰，当前路径）命中 → 环，返回闭合链 n1 → n2 → n1；自环同样命中。
fn intra_graph_cycle(graph: &GraphContent) -> Option<Vec<Arc<str>>> {
    let mut adjacency: HashMap<&str, Vec<&str>> = HashMap::default();
    for edge in &graph.edges {
        adjacency
            .entry(edge.source_id.as_ref())
            .or_default()
            .push(edge.target_id.as_ref());
    }

    let mut visiting: HashSet<&str> = HashSet::default();
    let mut done: HashSet<&str> = HashSet::default();
    let mut path: Vec<&str> = Vec::new();
    let mut cursors: Vec<usize> = Vec::new();

    for root in &graph.nodes {
        let root_id = root.id.as_ref();
        if done.contains(root_id) || visiting.contains(root_id) {
            continue;
        }
        path.push(root_id);
        visiting.insert(root_id);
        cursors.push(0);

        while let Some(current) = path.last().copied() {
            let cursor = cursors.last_mut().expect("cursors 与 path 同长");
            let next = adjacency
                .get(current)
                .and_then(|neighbors| neighbors.get(*cursor))
                .copied();
            *cursor += 1;

            let Some(next) = next else {
                // 邻接耗尽：灰→黑出栈
                visiting.remove(current);
                done.insert(current);
                path.pop();
                cursors.pop();
                continue;
            };

            if visiting.contains(&next) {
                // 灰命中 → 环：从重复节点截取并闭合显示
                let start = path.iter().position(|node| *node == next).unwrap_or(0);
                let mut chain: Vec<Arc<str>> = path[start..]
                    .iter()
                    .map(|node| Arc::from(*node))
                    .collect();
                chain.push(Arc::from(path[start]));
                return Some(chain);
            }
            if done.contains(&next) {
                continue;
            }
            path.push(next);
            visiting.insert(next);
            cursors.push(0);
        }
    }
    None
}
