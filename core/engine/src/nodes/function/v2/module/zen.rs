use crate::decision_graph::graph::{DecisionGraph, DecisionGraphConfig};
use crate::loader::DynamicLoader;
use crate::nodes::custom::DynamicCustomNode;
use crate::nodes::function::v2::error::{FunctionResult, ResultExt};
use crate::nodes::function::v2::listener::{RuntimeEvent, RuntimeListener};
use crate::nodes::function::v2::module::export_default;
use crate::nodes::function::v2::serde::JsValue;
use crate::nodes::NodeHandlerExtensions;
use rquickjs::module::{Declarations, Exports, ModuleDef};
use rquickjs::prelude::{Async, Func, Opt};
use rquickjs::{CatchResultExt, Ctx, Function, Object};
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;

use crate::nodes::function::http_handler::DynamicHttpHandler;

pub(crate) struct ZenListener {
    pub loader: DynamicLoader,
    pub custom_node: DynamicCustomNode,
    pub http_handler: DynamicHttpHandler,
    /// 祖先决策键链（跨文档 decisionNode/function 环检测）：
    /// 图进入时的链快照，由 extensions 在构造时捕获
    pub parent_chain: Option<Arc<[Arc<str>]>>,
}

impl RuntimeListener for ZenListener {
    fn on_event<'js>(
        &self,
        ctx: Ctx<'js>,
        event: RuntimeEvent,
    ) -> Pin<Box<dyn Future<Output = FunctionResult> + 'js>> {
        let loader = self.loader.clone();
        let custom_node = self.custom_node.clone();
        let http_handler = self.http_handler.clone();
        let parent_chain = self.parent_chain.clone();

        Box::pin(async move {
            if event != RuntimeEvent::Startup {
                return Ok(());
            };

            ctx.globals()
                .set(
                    "__evaluate",
                    Func::from(Async(
                        move |ctx: Ctx<'js>,
                              key: String,
                              context: JsValue,
                              opts: Opt<Object<'js>>| {
                            let loader = loader.clone();
                            let custom_node = custom_node.clone();
                            let http_handler = http_handler.clone();
                            let parent_chain = parent_chain.clone();

                            async move {
                                let config: Object = ctx.globals().get("config").or_throw(&ctx)?;

                                let iteration: u8 = config.get("iteration").or_throw(&ctx)?;
                                let max_depth: u8 = config.get("maxDepth").or_throw(&ctx)?;
                                let trace = opts
                                    .0
                                    .map(|opt| opt.get::<_, bool>("trace").unwrap_or_default())
                                    .unwrap_or_default();

                                let load_result = loader.load(key.as_str()).await;
                                let decision_content = load_result.or_throw(&ctx)?;

                                // 跨文档 decisionNode/function 环检测：
                                // key 已在祖先链 → 立即报精确环链（不再烧满 max_depth）
                                if let Some(chain) = &parent_chain {
                                    if chain.iter().any(|k| k.as_ref() == key) {
                                        let shown = format!(
                                            "{} → {}",
                                            chain
                                                .iter()
                                                .map(|k| k.as_ref())
                                                .collect::<Vec<&str>>()
                                                .join(" → "),
                                            key
                                        );
                                        return Err(rquickjs::Exception::throw_message(
                                            &ctx,
                                            &format!("Circular decision reference: {shown}"),
                                        ));
                                    }
                                }

                                let kind = decision_content.kind();
                                let Some(graph_content) = decision_content.into_graph_arc() else {
                                    return Err(rquickjs::Exception::throw_message(
                                        &ctx,
                                        &format!("decision '{key}' is a {kind}, expected graph"),
                                    ));
                                };
                                let mut sub_tree = DecisionGraph::try_new(DecisionGraphConfig {
                                    content: graph_content,
                                    max_depth,
                                    iteration: iteration + 1,
                                    trace,
                                    extensions: NodeHandlerExtensions {
                                        loader: loader.clone(),
                                        custom_node: custom_node.clone(),
                                        http_handler: http_handler.clone(),
                                        ..Default::default()
                                    },
                                    // v1 限制：function 模块子树暂不透传执行上下文
                                    // （ctx 为 rquickjs 作用域，需模块级捕获通道，见提案 D2 备注）
                                    execution_context: None,
                                    // 环检测：子图继承祖先链 + 本次调用 key
                                    parent_chain: Some({
                                        let mut extended: Vec<Arc<str>> =
                                            parent_chain.as_ref().map_or(Vec::new(), |chain| {
                                                chain.to_vec()
                                            });
                                        extended.push(key.clone().into());
                                        Arc::from(extended.into_boxed_slice())
                                    }),
                                })
                                .or_throw(&ctx)?;

                                let response = sub_tree.evaluate(context.0).await.or_throw(&ctx)?;
                                let k = serde_json::to_value(response).or_throw(&ctx)?.into();

                                return rquickjs::Result::Ok(JsValue(k));
                            }
                        },
                    )),
                )
                .catch(&ctx)?;

            Ok(())
        })
    }
}

fn evaluate_expression<'js>(
    ctx: Ctx<'js>,
    expression: String,
    context: JsValue,
) -> rquickjs::Result<JsValue> {
    let s = zen_expression::evaluate_expression(expression.as_str(), context.0).or_throw(&ctx)?;

    Ok(JsValue(s))
}

fn evaluate_unary_expression<'js>(
    ctx: Ctx<'js>,
    expression: String,
    context: JsValue,
) -> rquickjs::Result<bool> {
    let s =
        zen_expression::evaluate_unary_expression(expression.as_str(), context.0).or_throw(&ctx)?;

    Ok(s)
}

fn evaluate<'js>(
    ctx: Ctx<'js>,
    key: String,
    context: JsValue,
    opts: Opt<Object<'js>>,
) -> rquickjs::Result<rquickjs::Value<'js>> {
    let s: Function = ctx.globals().get("__evaluate").or_throw(&ctx)?;
    let result: rquickjs::Value = s.call((key, context, opts)).or_throw(&ctx)?;
    Ok(result)
}

pub struct ZenModule;

impl ModuleDef for ZenModule {
    fn declare<'js>(decl: &Declarations<'js>) -> rquickjs::Result<()> {
        decl.declare("evaluateExpression")?;
        decl.declare("evaluateUnaryExpression")?;
        decl.declare("evaluate")?;

        decl.declare("default")?;

        Ok(())
    }

    fn evaluate<'js>(ctx: &Ctx<'js>, exports: &Exports<'js>) -> rquickjs::Result<()> {
        export_default(ctx, exports, |default| {
            default.set("evaluateExpression", Func::from(evaluate_expression))?;
            default.set(
                "evaluateUnaryExpression",
                Func::from(evaluate_unary_expression),
            )?;
            default.set("evaluate", Func::from(evaluate))?;

            Ok(())
        })
    }
}
