//! Runs a Lua app state in a unit test: the game's own scripts, event bus, task queue, physics and GUI,
//! with a renderer that has no GPU (`Renderer::new_headless`), no window and no audio device.
//!
//! `lua_states.txt` lists the test states of `script/States/App/Tests` that pass this way, and
//! `lua_test_states_pass` runs each of them in a process of its own: a state starts from a fresh
//! engine, and one that crashes takes no other with it. `slow_lua_test_states_pass` runs the slow ones.
//! To run one by hand:
//!
//! ```sh
//! LTHEORY_HEADLESS_STATE=Economy/RecipeChainTest \
//!     cargo test -p phx --lib run_one_state -- --ignored --nocapture
//! ```
//!
//! A run that takes longer than `MAX_TIME` (an economy run, `tools/economy`) sets
//! `LTHEORY_HEADLESS_MAX_S`, the real seconds it gets.

#![allow(unsafe_code)]

use std::cell::RefCell;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::rc::Rc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{LazyLock, Mutex};
use std::time::{Duration, Instant};

use mlua::{Function, LightUserData, Lua};

use super::{EventBus, ExitCode, ExitRequest, TaskQueue};
use crate::input::Input;
use crate::render::{Font, Renderer};
use crate::system::TimeStamp;
use crate::ui::hmgui::HmGui;
use crate::window::Window;

/// A function or constant the engine exports to Lua: its name and address.
pub struct FfiSymbol(pub &'static str, pub *const ());

// The address of a function or an immutable static.
unsafe impl Sync for FfiSymbol {}

/// Everything `#[luajit_ffi]` exports, a slice per type.
#[linkme::distributed_slice]
pub static FFI_SYMBOLS: [&'static [FfiSymbol]];

/// The exports written by hand.
macro_rules! symbols {
    ($($path:path),* $(,)?) => {
        &[$(FfiSymbol(
            {
                // The path's last segment.
                const PATH: &str = stringify!($path);
                PATH
            },
            $path as *const (),
        )),*]
    };
}
static MANUAL_SYMBOLS: &[FfiSymbol] = symbols![
    crate::error::Error_Print,
    crate::render::Material_Params,
    crate::render::RenderPass_Alloc,
    crate::render::SceneList_AddBody,
    crate::render::SceneList_AddTransform,
    crate::render::SceneList_Users,
    crate::render::SceneList_Visible,
    crate::system::Memory_Alloc,
    crate::system::Memory_Calloc,
    crate::system::Memory_Free,
    crate::system::Memory_MemCopy,
    crate::system::Memory_MemMove,
    crate::system::Memory_Realloc,
    crate::system::MemPool_Alloc,
    crate::system::MemPool_Clear,
    crate::system::MemPool_Create,
    crate::system::MemPool_CreateAuto,
    crate::system::MemPool_Dealloc,
    crate::system::MemPool_Free,
    crate::system::MemPool_GetCapacity,
    crate::system::MemPool_GetSize,
];

static SYMBOLS: LazyLock<HashMap<&str, usize>> = LazyLock::new(|| {
    let generated = FFI_SYMBOLS.iter().copied().flatten();
    generated
        .chain(MANUAL_SYMBOLS)
        .map(|FfiSymbol(path, address)| {
            let name = path.rsplit("::").next().unwrap_or(path).trim();
            (name, *address as usize)
        })
        .collect()
});

/// Lets a Lua state of a unit test call the engine (see `headless.lua`).
pub fn resolve_ffi(lua: &Lua) -> mlua::Result<()> {
    let symbol = lua.create_function(|_, name: String| {
        let address = SYMBOLS.get(name.as_str());
        Ok(address.map(|address| LightUserData(*address as *mut _)))
    })?;
    lua.load(include_str!("headless.lua"))
        .set_name("@engine/lib/phx/src/engine/headless.lua")
        .call(symbol)
}

/// Where the app of process `pid` keeps its files (settings, saves, caches): not the user's own folder.
pub fn data_dir(pid: u32) -> PathBuf {
    std::env::temp_dir().join(format!("ltr_headless_{pid}"))
}

/// The time a state gets to end in: one still running then has no verdict.
const MAX_TIME: Duration = Duration::from_secs(120);

const MAX_TIME_VAR: &str = "LTHEORY_HEADLESS_MAX_S";

/// The time this process's state gets: the seconds `LTHEORY_HEADLESS_MAX_S` says, or else `MAX_TIME`.
fn max_time() -> Duration {
    max_time_from(std::env::var(MAX_TIME_VAR).ok().as_deref())
}

fn max_time_from(seconds: Option<&str>) -> Duration {
    let Some(seconds) = seconds else {
        return MAX_TIME;
    };
    match seconds.parse() {
        Ok(seconds) if seconds > 0 => Duration::from_secs(seconds),
        _ => panic!("{MAX_TIME_VAR} must be whole seconds above 0, not {seconds:?}"),
    }
}

/// The shortest frame, as with vsync on a 60 Hz display: without a GPU to wait for, frames take so
/// little time that the states counting them, or simulating by them, would see something no game does.
const MIN_FRAME: Duration = Duration::from_micros(16_667);

/// Runs an app state as `MainLoop` does, until it asks to exit, and returns the code it asked for;
/// `None` if it never does.
fn run_state(app: &str) -> mlua::Result<Option<ExitCode>> {
    let lua = unsafe { Lua::unsafe_new() };
    resolve_ffi(&lua)?;
    crate::system::save::register_lua(&lua)?;

    let globals = lua.globals();
    globals.set("__debug__", cfg!(debug_assertions))?;
    globals.set("__embedded__", true)?;
    globals.set("__checklevel__", 0)?;
    globals.set("__app__", app)?;
    lua.load(Path::new("script/Main.lua")).exec()?;

    // The engine's parts, boxed: Lua holds their addresses. Declared after `lua`, so dropped before it.
    let init_time = TimeStamp::now();
    let exit_request = Rc::new(RefCell::new(ExitRequest::default()));
    let mut renderer = Box::new(Renderer::new_headless());
    let mut gui = Box::new(HmGui::new(&mut renderer, 1.0));
    let mut window = Box::new(Window::default());
    let mut input = Box::new(Input::default());
    let mut event_bus = Box::new(EventBus::new());
    let mut task_queue = Box::new(TaskQueue::new());

    // What `SetEngine` does. An `Engine` owns an OS window, so `Engine` is a table with its methods.
    let engine = lua.create_table()?;
    engine.set(
        "getTime",
        lua.create_function(move |_, _: mlua::Value| Ok(init_time.get_elapsed()))?,
    )?;
    let request = exit_request.clone();
    let exit_with_code = lua.create_function(move |_, (_, code): (mlua::Value, ExitCode)| {
        request.borrow_mut().request(code);
        Ok(())
    })?;
    engine.set("exitWithCode", exit_with_code)?;
    let request = exit_request.clone();
    let exit = lua.create_function(move |_, _: mlua::Value| {
        request.borrow_mut().request(libc::EXIT_SUCCESS);
        Ok(())
    })?;
    engine.set("exit", exit)?;

    let address = |part: *mut ()| LightUserData(part.cast());
    let parts = lua.create_table()?;
    parts.set("EventBus", address((&raw mut *event_bus).cast()))?;
    parts.set("TaskQueue", address((&raw mut *task_queue).cast()))?;
    parts.set("Input", address((&raw mut *input).cast()))?;
    parts.set("Window", address((&raw mut *window).cast()))?;
    parts.set("HmGui", address((&raw mut *gui).cast()))?;
    parts.set("Renderer", address((&raw mut *renderer).cast()))?;
    lua.load(
        r#"
        local engine, parts = ...
        Engine = engine
        EventBus = ffi.cast('EventBus*', parts.EventBus)
        TaskQueue = ffi.cast('TaskQueue*', parts.TaskQueue)
        Input = ffi.cast('Input*', parts.Input)
        Window = ffi.cast('Window*', parts.Window)
        Gui = ffi.cast('HmGui*', parts.HmGui)
        Renderer = ffi.cast('Renderer*', parts.Renderer)
        for name, get in pairs({
            eventBus = EventBus, taskQueue = TaskQueue, input = Input, window = Window, hmGui = Gui,
            renderer = Renderer,
        }) do
            engine[name] = function() return get end
        end

        -- Asteroids are meshed from a volume drawn on the GPU, which reads back blank here: no rock, and
        -- a collision hull of nothing. They all get a plain ellipsoid instead, so the states that only
        -- need rocks to be there run. A state that checks a rock's shape can't be listed.
        local fields = {}
        SDF.FromTex3D = function(volume)
            local n = math.min(volume:getSize().x, 20)
            if not fields[n] then
                local field = SDF.Create(n, n, n)
                for z = 0, n - 1 do
                    for y = 0, n - 1 do
                        for x = 0, n - 1 do
                            local px, py, pz = x / (n - 1) - 0.5, y / (n - 1) - 0.5, z / (n - 1) - 0.5
                            local d = math.sqrt((px / 0.42) ^ 2 + (py / 0.36) ^ 2 + (pz / 0.31) ^ 2) - 1
                            field:set(x, y, z, 0.3 * d) -- negative inside
                        end
                    end
                end
                fields[n] = field
            end
            return fields[n]
        end
        "#,
    )
    .call::<()>((engine, parts))?;

    let call = |name: &str| globals.get::<Function>(name)?.call::<()>(());
    let is_requested = || exit_request.borrow().is_requested();

    call("InitSystem")?;
    if !is_requested() {
        call("AppInit")?;
    }
    let (start, max_time) = (Instant::now(), max_time());
    while !is_requested() && start.elapsed() < max_time {
        let frame_start = Instant::now();
        input.update_gamepad(|state| state.update());
        Font::next_frame();
        call("AppEventLoop")?;
        input.reset();
        renderer.end_frame_triple_buffered();
        std::thread::sleep(MIN_FRAME.saturating_sub(frame_start.elapsed()));
    }
    let code = is_requested().then(|| exit_request.borrow().code());
    call("AppClose")?;

    Ok(code)
}

const STATE_VAR: &str = "LTHEORY_HEADLESS_STATE";
const VERDICT: &str = "HEADLESS_VERDICT";

/// The child process of `assert_pass`: runs the state `LTHEORY_HEADLESS_STATE` names.
#[test]
#[ignore = "runs the one state LTHEORY_HEADLESS_STATE names"]
fn run_one_state() {
    let Ok(app) = std::env::var(STATE_VAR) else {
        return;
    };
    std::env::set_current_dir(concat!(env!("CARGO_MANIFEST_DIR"), "/../../..")).unwrap();

    // What the scripts log, shown when the state fails.
    let _ = tracing_subscriber::fmt()
        .with_max_level(tracing::Level::INFO)
        .without_time()
        .with_target(false)
        .with_ansi(false)
        .try_init();

    // A script that never returns has no verdict either.
    let max_time = max_time();
    std::thread::spawn(move || {
        std::thread::sleep(max_time + Duration::from_secs(30));
        println!("{VERDICT} none");
        std::process::exit(1);
    });

    // A process id is used again: one that crashed may have left its files.
    let _ = std::fs::remove_dir_all(data_dir(std::process::id()));
    let result = run_state(&app);
    let _ = std::fs::remove_dir_all(data_dir(std::process::id()));
    let verdict = result.unwrap_or_else(|err| panic!("{app}: {err}"));
    // The exit status alone would also be 0 for a test filter that matches nothing.
    match verdict {
        Some(code) => println!("{VERDICT} {code}"),
        None => println!("{VERDICT} none"),
    }
    assert_eq!(verdict, Some(libc::EXIT_SUCCESS), "{app} failed");
}

/// Runs a state in its own process. `Err` has what it printed.
fn run_in_process(state: &str) -> Result<(), String> {
    let child = Command::new(std::env::current_exe().unwrap())
        .args(["--ignored", "--exact", "--nocapture"])
        .arg(
            concat!(module_path!(), "::run_one_state")
                .split_once("::")
                .unwrap()
                .1,
        )
        .env(STATE_VAR, state)
        .env_remove(MAX_TIME_VAR)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|err| format!("could not start: {err}"))?;
    let data_dir = data_dir(child.id());
    let output = child.wait_with_output();
    // A state that crashed left its files.
    let _ = std::fs::remove_dir_all(data_dir);
    let output = output.map_err(|err| format!("could not be read: {err}"))?;
    let stdout = String::from_utf8_lossy(&output.stdout);
    let passed = stdout
        .lines()
        .any(|line| line.trim_end() == format!("{VERDICT} {}", libc::EXIT_SUCCESS));
    if passed && output.status.success() {
        return Ok(());
    }
    let stderr = String::from_utf8_lossy(&output.stderr);
    let all: Vec<_> = stdout.lines().chain(stderr.lines()).collect();
    let tail = all[all.len().saturating_sub(40)..].join("\n    ");
    Err(format!("{}\n    {tail}", output.status))
}

#[test]
fn a_long_run_can_ask_for_more_time() {
    assert_eq!(max_time_from(None), MAX_TIME);
    assert_eq!(max_time_from(Some("3600")), Duration::from_secs(3600));
    for wrong in ["", "0", "-1", "1h"] {
        let asked = std::panic::catch_unwind(|| max_time_from(Some(wrong)));
        assert!(asked.is_err(), "{wrong:?} was taken");
    }
}

#[test]
fn lua_test_states_pass() {
    assert_pass(1, |line| (!line.starts_with("slow ")).then_some(line));
}

#[test]
#[ignore = "takes minutes"]
fn slow_lua_test_states_pass() {
    // Each has a whole star system running.
    assert_pass(4, |line| line.strip_prefix("slow "));
}

/// Every state `pick` takes from the lines of `lua_states.txt` ends with the success exit code. One that
/// fails, crashes, no longer exists or never ends is a failure: none is skipped. One state runs at a time
/// for every `cores` of the machine.
fn assert_pass(cores: usize, pick: impl Fn(&'static str) -> Option<&'static str>) {
    let states: Vec<_> = include_str!("lua_states.txt")
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty() && !line.starts_with('#'))
        .filter_map(pick)
        .collect();
    assert!(!states.is_empty());

    let next = AtomicUsize::new(0);
    let failures = Mutex::new(Vec::new());
    let threads = std::thread::available_parallelism().map_or(2, |n| n.get());
    let threads = (threads / cores).max(1);
    std::thread::scope(|scope| {
        for _ in 0..threads.min(states.len()) {
            scope.spawn(|| {
                while let Some(state) = states.get(next.fetch_add(1, Ordering::Relaxed)) {
                    let start = Instant::now();
                    let result = run_in_process(state);
                    println!(
                        "{} {state} ({:.1} s)",
                        if result.is_ok() { "pass" } else { "FAIL" },
                        start.elapsed().as_secs_f64()
                    );
                    if let Err(why) = result {
                        failures.lock().unwrap().push(format!("{state}: {why}"));
                    }
                }
            });
        }
    });

    let failures = failures.into_inner().unwrap();
    assert!(
        failures.is_empty(),
        "{} of {} Lua test states failed:\n{}",
        failures.len(),
        states.len(),
        failures.join("\n")
    );
}
