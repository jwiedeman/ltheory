use std::io::ErrorKind;
use std::path::PathBuf;
use std::{env, fs};

#[cfg(not(test))]
use directories::ProjectDirs;
use tracing::error;

/// Where an app keeps its files for this user, or in a folder of its own
/// under `LTHEORY_DATA_DIR` (a test run that must leave the user's alone).
#[cfg(not(test))]
fn data_dir(org: &str, app: &str) -> Option<PathBuf> {
    if let Some(dir) = env::var_os("LTHEORY_DATA_DIR").filter(|d| !d.is_empty()) {
        return Some(PathBuf::from(dir).join(app));
    }
    ProjectDirs::from("", org, app).map(|dirs| dirs.data_dir().to_path_buf())
}
/// Unit tests keep theirs out of the user's: without a GPU the caches a game writes are blank.
#[cfg(test)]
fn data_dir(_org: &str, app: &str) -> Option<PathBuf> {
    Some(crate::engine::headless::data_dir(std::process::id()).join(app))
}

#[repr(C)]
pub struct Directory {
    pub iterator: fs::ReadDir,
}

#[luajit_ffi_gen::luajit_ffi]
impl Directory {
    pub fn open(path: &str) -> Option<Self> {
        match fs::read_dir(path) {
            Ok(dir) => Some(Self { iterator: dir }),
            Err(err) => {
                error!("Cannot open directory: {path}. Error: {err}");

                None
            }
        }
    }

    pub fn get_next(&mut self) -> Option<String> {
        match self.iterator.next() {
            Some(Ok(dir)) => dir.file_name().to_str().map(|s| s.to_string()),
            Some(Err(err)) => {
                error!("Cannot get next item in the folder. Error: {err}");
                None
            }
            None => None,
        }
    }

    pub fn change(cwd: &str) -> bool {
        if let Err(err) = env::set_current_dir(cwd) {
            error!("Cannot change current directory. Error: {err}");
            return false;
        }
        true
    }

    pub fn create(path: &str) -> bool {
        if let Err(err) = fs::create_dir(path) {
            if err.kind() != ErrorKind::AlreadyExists {
                error!("Failed to create directory. Error: {err}");
                return false;
            }
        }
        true
    }

    pub fn get_current() -> Option<String> {
        match env::current_dir() {
            Ok(path) => path.to_str().map(|path_str| path_str.into()),
            Err(err) => {
                error!("Cannot get current directory. Error: {err}");
                None
            }
        }
    }

    pub fn get_pref_path(org: &str, app: &str) -> Option<String> {
        if let Some(path) = data_dir(org, app) {
            if let Err(err) = std::fs::create_dir_all(&path) {
                error!("Cannot create project dir: {path:?}. Error: {err}");
                None
            } else if let Some(path_str) = path.to_str() {
                Some(format!("{path_str}/"))
            } else {
                error!("Path is not valid UTF-8: {path:?}");
                None
            }
        } else {
            error!("Cannot get project directory.");
            None
        }
    }

    pub fn remove(path: &str) -> bool {
        if let Err(err) = fs::remove_dir(path) {
            error!("Cannot remove directory. Error: {err}");
            return false;
        }
        true
    }
}
