//! Every Lua file in the repository compiles.
//!
//! The Lua layer has no other automated coverage: the test states under
//! `script/States/App/Tests/` run inside the game binary and need a window, so
//! CI never loads them. A file that does not parse — a syntax error, or a
//! conflict marker left by an out-of-order merge of a stacked branch — would
//! otherwise reach a release with every check green.
//!
//! This compiles each chunk without running it, so it reports a file that
//! cannot parse and says nothing about what the file does.

use std::fs;
use std::path::{Path, PathBuf};

/// The repository root, from this crate's manifest directory.
fn repo_root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .expect("phx lives three directories below the repository root")
        .to_path_buf()
}

/// Every `.lua` file under `dir`, recursively. Skips build output.
fn lua_files(dir: &Path, found: &mut Vec<PathBuf>) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            if path
                .file_name()
                .is_some_and(|n| n == "target" || n == ".git")
            {
                continue;
            }
            lua_files(&path, found);
        } else if path.extension().is_some_and(|e| e == "lua") {
            found.push(path);
        }
    }
}

#[test]
fn every_lua_file_parses() {
    let root = repo_root();
    let mut files = Vec::new();
    lua_files(&root.join("script"), &mut files);
    lua_files(&root.join("engine"), &mut files);
    files.sort();

    assert!(
        !files.is_empty(),
        "found no Lua files under {}: is the repository root wrong?",
        root.display()
    );

    let lua = mlua::Lua::new();
    let mut failures = Vec::new();

    for path in &files {
        let shown = path
            .strip_prefix(&root)
            .unwrap_or(path)
            .display()
            .to_string();
        let source = match fs::read(path) {
            Ok(bytes) => bytes,
            Err(e) => {
                failures.push(format!("{shown}: could not be read: {e}"));
                continue;
            }
        };
        // Compile only: this never runs the chunk.
        if let Err(e) = lua.load(&source[..]).set_name(&shown).into_function() {
            failures.push(format!("{shown}: {e}"));
        }
    }

    assert!(
        failures.is_empty(),
        "{} of {} Lua files do not parse:\n{}",
        failures.len(),
        files.len(),
        failures.join("\n")
    );
}
