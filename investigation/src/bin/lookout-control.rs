//! Manage installation separately. The stdio server does not link profile-writing code.
#[path = "../control.rs"]
mod control;

fn main() -> std::process::ExitCode {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    let args: Vec<_> = args.iter().map(|arg| arg.to_str().unwrap_or("")).collect();
    let result = match args[..] {
        [command @ ("install" | "start" | "status" | "stop")] => control::run(command),
        ["start", "--profiles"] => control::run("start --profiles"),
        ["stop", "--profiles"] => control::run("stop --profiles"),
        _ => Err(
            "Usage: lookout-control install | start [--profiles] | status | stop [--profiles]"
                .into(),
        ),
    };
    if let Err(message) = result {
        eprintln!("{message}");
        return std::process::ExitCode::from(2);
    }
    std::process::ExitCode::SUCCESS
}
