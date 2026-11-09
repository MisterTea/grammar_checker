//! Platform-independent parts of the Windows grammar checker: the prompts,
//! the checking pipeline, llama-server, the model download, and the
//! coordinator that decides what is shown.

pub mod carryover;
pub mod chunker;
pub mod coordinator;
pub mod engine;
pub mod grammar_rewrite;
pub mod model;
pub mod parser;
pub mod policy;
pub mod prompts;
pub mod runtime;
pub mod scripted;
pub mod settings;
pub mod state;
pub mod suggestion;
pub mod text;
