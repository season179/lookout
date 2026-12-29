//! Manage installation separately. The stdio server does not link profile-writing code.
#[path = "../control.rs"]
mod control;

fn main() -> std::process::ExitCode {
    let mut args = std::env::args_os().skip(1);
    let command = args.next();
    let result = match (command.as_deref().and_then(|arg| arg.to_str()), args.next()) {
        (Some(cmd @ ("install" | "start" | "status" | "stop")), None) => control::run(cmd),
        _ => Err("Usage: lookout-control install | start | status | stop".into()),
    };
    if let Err(message) = result {
        eprintln!("{message}");
        return std::process::ExitCode::from(2);
    }
    std::process::ExitCode::SUCCESS
}
