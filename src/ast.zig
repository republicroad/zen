//! Arena-allocated FEEL AST. All nodes are non-mutating after construction;
//! every node carries a source span (byte offsets).

const num = @import("num.zig");
const temporal = @import("temporal.zig");

pub const Span = struct {
    start: u32,
    end: u32,
};

pub const UnaryOp = enum { neg, pos };

pub const BinaryOp = enum {
    add,
    sub,
    mul,
    div,
    pow,
    eq,
    neq,
    lt,
    lte,
    gt,
    gte,
    and_op,
    or_op,
};

pub const Unary = struct {
    op: UnaryOp,
    operand: *Node,
};

pub const Binary = struct {
    op: BinaryOp,
    lhs: *Node,
    rhs: *Node,
};

pub const If = struct {
    cond: *Node,
    then: *Node,
    els: *Node,
};

pub const InTest = struct {
    value: *Node,
    /// Interval or expression nodes; a synthetic `.list` node carries the
    /// parsed option set out of the memoized `in_rhs` rule.
    options: []*Node,
};

pub const Between = struct {
    value: *Node,
    lo: *Node,
    hi: *Node,
};

pub const Prefix = enum { none, lt, lte, gt, gte, eq, neq };

pub const Interval = struct {
    start: *Node,
    end: *Node,
    /// true = exclusive boundary ('(' / ')'), false = inclusive ('[' / ']').
    open_start: bool,
    open_end: bool,
    /// Set for comparison-prefix range literals ((<10), (=x), ...).
    prefix: Prefix = .none,
};

/// Range expression `lo..hi`: evaluates to the list of integers from lo
/// to hi inclusive (descending when lo > hi).
pub const Range = struct {
    lo: *Node,
    hi: *Node,
};

pub const Nav = struct {
    base: *Node,
    key: []const u8,
};

pub const Index = struct {
    base: *Node,
    idx: *Node,
};

pub const Call = struct {
    /// Function name as written (multi-word builtins are joined).
    name: []const u8,
    args: []*Node,
};

pub const Entry = struct {
    key: []const u8,
    value: *Node,
};

pub const ForExpr = struct {
    var_name: []const u8,
    list: *Node,
    body: *Node,
    /// Additional bindings: `for i in xs, j in ys return ...` (the loop
    /// is the cartesian product, binding i outer, j inner).
    more: []const MoreBind = &[_]MoreBind{},
};

pub const MoreBind = struct {
    var_name: []const u8,
    list: *Node,
};

pub const QuantKind = enum { some, every };

pub const Quantified = struct {
    kind: QuantKind,
    var_name: []const u8,
    list: *Node,
    condition: *Node,
};

pub const FuncLit = struct {
    params: []const []const u8,
    body: *Node,
};

pub const Invoke = struct {
    callee: *Node,
    args: []*Node,
};

pub const NotUnary = struct {
    args: []*Node,
};

/// Membership option with a comparison prefix (`x in < 5`, `x in !=10`):
/// the tested value compared against `rhs` with `op`.
pub const CmpTest = struct {
    op: BinaryOp,
    rhs: *Node,
};

/// Call argument with parameter name (`round up(n: 5.5, scale: 0)`).
pub const NamedArg = struct {
    key: []const u8,
    value: *Node,
};

/// `x instance of range<number>` — type_name is normalized (lowercase,
/// whitespace stripped: `dateandtime`, `range<number>`, …).
pub const InstanceOf = struct {
    value: *Node,
    type_name: []const u8,
};

pub const Kind = union(enum) {
    null_lit,
    true_lit,
    false_lit,
    number: num.Impl.Number,
    string: []const u8,
    name: []const u8,
    list: []*Node,
    context: []Entry,
    interval: Interval,
    range: Range,
    unary: Unary,
    binary: Binary,
    if_expr: If,
    in_test: InTest,
    between: Between,
    nav: Nav,
    index: Index,
    call: Call,
    for_expr: ForExpr,
    quantified: Quantified,
    func_lit: FuncLit,
    invoke: Invoke,
    /// Unary-tests: the `?` input reference.
    input_ref,
    /// Unary-tests: `-` meaning "any input value".
    any_true,
    /// Unary-tests: `not(a, b, ...)` — true when the input matches none.
    not_unary: NotUnary,
    /// Unary-tests wrapper: the wrapped expression is compared for
    /// equality with the input unless it evaluates to a boolean itself.
    unary_test: *Node,
    /// Membership option with comparison prefix (`< 5`, `>=10`, `=10`).
    cmp_test: CmpTest,
    /// Call argument with parameter name.
    named_arg: NamedArg,
    /// `x instance of T` type test.
    instance_of: InstanceOf,
    /// `@"..."` temporal literal (date / time / date-time / durations).
    temporal: temporal.Value,
};

pub const Node = struct {
    span: Span,
    kind: Kind,
};
