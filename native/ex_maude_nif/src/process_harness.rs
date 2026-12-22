//! Test root for the modules that do not need BEAM symbols.
//!
//! The loadable library cannot be linked into a test binary, so this file
//! compiles its VM-independent modules on their own.

mod process;
mod response;
