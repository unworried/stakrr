//! Ref names of the fixture stack, whose work branch is `work`. Tests use these
//! instead of composing layout prefixes, so a layout change touches one file.
const layout = @import("stakrr").layout;

pub const name = "work";
pub const manifest = layout.stacks_prefix ++ name;
pub const session = layout.sessions_prefix ++ name;
pub const oplog = layout.oplogs_prefix ++ name;
/// the fixture stack's publication intent (cut, fix, restack and reset)
pub const transaction = layout.transactions_prefix ++ name;
/// the repository-wide intent (migration and repository-level writes)
pub const repo_transaction = layout.transaction_ref;
/// full ref prefix of fixture layers, from the default layer prefix
pub const layer_prefix = layout.branch_prefix ++ layout.default_layer_prefix;
