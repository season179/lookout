//! The three remote tools only use supplied arguments. Project access is a
//! separate command-line entry point and is never dispatched through MCP.
mod decisions;
mod discover;
mod excerpt;
mod files;
mod json;
mod mcp;
mod planner;
mod transport;

use serde_json::Value;
use std::io::{self, Read, Write};
use std::path::PathBuf;
use std::process::ExitCode;
use std::sync::LazyLock;

pub type Request = dyn Fn(&Value, u64) -> Result<Value, &'static str>;
const PLAN: &str = "lookout_investigate";
const MAX_INPUT: usize = 8 * 1024 * 1024;
const TOO_LARGE: &str = "The request is larger than 8 MiB. Send shorter evidence.";
const DISABLED: &str = "Investigation routing is off. Use ordinary tools.";
const IO_ERROR: &str = "Unable to read input or write output. Use ordinary tools.";
const USAGE: &str =
    "Usage: lookout-investigation --mcp | --tools | --plan | --rank | --decide | --local QUESTION";
static TOOLS: LazyLock<Value> = LazyLock::new(|| {
    serde_json::from_str(include_str!("../tools.json")).expect("valid tool schemas")
});

struct Runtime {
    switch: PathBuf,
    request: &'static Request,
}

impl Runtime {
    fn enabled(&self) -> bool {
        self.switch.symlink_metadata().is_ok_and(|m| m.is_file())
    }

    fn list(&self) -> Value {
        if self.enabled() {
            TOOLS.clone()
        } else {
            Value::Array(Vec::new())
        }
    }

    fn invoke(&self, name: &str, data: &Value) -> Result<Value, &'static str> {
        if !self.enabled() {
            return Err(DISABLED);
        }
        match name {
            PLAN => planner::plan(data, self.request),
            "drex_decide" | "drex_rank" => decisions::invoke(name, data, self.request),
            _ => Err("Unknown decision tool."),
        }
    }

    fn local(&self, question: &str) -> Result<Value, String> {
        if question.trim().is_empty() || question.chars().count() > 2400 {
            return Err("Provide a question of 1 to 2400 characters.".into());
        }
        let (log, truncated) = excerpt::read(io::stdin().lock()).map_err(|_| IO_ERROR)?;
        if log.trim().is_empty() {
            return Err("Pipe the test failure output to stdin.".into());
        }
        let cwd = std::env::current_dir()
            .map_err(|_| "Unable to read the project directory. Use ordinary tools.")?;
        let root = files::Root::open(&cwd)?;
        planner::local(
            &root,
            question,
            &log,
            truncated,
            &|| self.enabled(),
            self.request,
        )
        .map_err(String::from)
    }
}

fn run() -> Result<u8, String> {
    let mut args = std::env::args_os().skip(1);
    let mode = args.next();
    let extra = args.next();
    let mode = mode.as_deref().and_then(|s| s.to_str()).ok_or(USAGE)?;
    if (mode == "--local") != extra.is_some() || args.next().is_some() {
        return Err(USAGE.into());
    }
    let runtime = Runtime {
        switch: std::env::current_exe()
            .map_err(|_| DISABLED)?
            .with_file_name("ENABLED"),
        request: &transport::request,
    };
    let value = match mode {
        "--help" | "-h" => {
            println!("{USAGE}");
            return Ok(0);
        }
        "--version" => {
            println!("lookout-investigation {}", env!("CARGO_PKG_VERSION"));
            return Ok(0);
        }
        "--mcp" => {
            mcp::serve(&runtime, io::stdin().lock(), io::stdout().lock()).map_err(|_| IO_ERROR)?;
            return Ok(0);
        }
        "--tools" => runtime.list(),
        "--plan" | "--rank" | "--decide" | "--local" if !runtime.enabled() => {
            return Err(DISABLED.into());
        }
        "--local" => runtime.local(extra.as_deref().and_then(|s| s.to_str()).ok_or(USAGE)?)?,
        "--plan" | "--rank" | "--decide" => {
            let name = match mode {
                "--plan" => PLAN,
                "--rank" => "drex_rank",
                _ => "drex_decide",
            };
            let mut input = Vec::new();
            io::stdin()
                .lock()
                .take(MAX_INPUT as u64 + 1)
                .read_to_end(&mut input)
                .map_err(|_| IO_ERROR)?;
            if input.len() > MAX_INPUT {
                return Err(TOO_LARGE.into());
            }
            runtime.invoke(name, &json::parse(&input)?)?
        }
        _ => return Err(USAGE.into()),
    };
    writeln!(io::stdout().lock(), "{value}").map_err(|_| IO_ERROR)?;
    Ok(if value["method"] == "unavailable" {
        3
    } else {
        0
    })
}

fn main() -> ExitCode {
    match run() {
        Ok(code) => ExitCode::from(code),
        Err(message) => {
            eprintln!("{message}");
            ExitCode::from(2)
        }
    }
}
