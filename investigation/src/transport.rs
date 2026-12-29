//! Only these two system programs may run. No shell, caller-provided endpoint,
//! config file, automatic retry, or credentials on the command line.
use crate::json::parse;
use serde_json::Value;
use std::io::{Read, Write};
use std::process::{Command, Stdio};
use std::time::Duration;
use wait_timeout::ChildExt;

pub const MODEL: &str = "drex-max-v2.5";
const ENDPOINT: &str = "https://console.nace.ai/v1/systemone";
const SERVICE: &str = "local.t3-worker-monitor.nace";
const MAX_REPLY: usize = 65_536;
const CREDENTIAL: &str = "credential_unavailable";
const TRANSPORT: &str = "transport";
const INVALID: &str = "invalid_response";

fn capture(cmd: &mut Command, input: &[u8], timeout: Duration) -> Result<Vec<u8>, &'static str> {
    let mut child = cmd
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|_| TRANSPORT)?;
    let mut writer = child.stdin.take().expect("piped stdin");
    let reader = child.stdout.take().expect("piped stdout");
    // Drain both pipes while waiting. The payload or response may be larger
    // than the OS pipe capacity. On timeout reap the child before joining.
    std::thread::scope(|scope| {
        let write = scope.spawn(move || writer.write_all(input));
        let read = scope.spawn(move || {
            let mut bytes = Vec::new();
            reader.take(MAX_REPLY as u64 + 1).read_to_end(&mut bytes)?;
            Ok::<_, std::io::Error>(bytes)
        });
        let status = match child.wait_timeout(timeout) {
            Ok(Some(status)) => status,
            failure => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(if failure.is_err() {
                    TRANSPORT
                } else {
                    "timeout"
                });
            }
        };
        let output = read.join().map_err(|_| TRANSPORT)?.map_err(|_| TRANSPORT)?;
        if output.len() > MAX_REPLY || status.code() == Some(63) {
            return Err(INVALID);
        }
        if status.code() == Some(28) {
            return Err("timeout");
        }
        if !status.success() || !matches!(write.join(), Ok(Ok(()))) {
            return Err(TRANSPORT);
        }
        Ok(output)
    })
}

fn key() -> Result<String, &'static str> {
    let key = match std::env::var("NACE_API_KEY") {
        Ok(key) if !key.is_empty() => key,
        _ => {
            let account = ["LOGNAME", "USER"]
                .iter()
                .find_map(|name| std::env::var(name).ok().filter(|name| !name.is_empty()))
                .ok_or(CREDENTIAL)?;
            let command = &mut Command::new("/usr/bin/security");
            command.args(["find-generic-password", "-s", SERVICE, "-a", &account, "-w"]);
            let bytes =
                capture(command, b"", Duration::from_millis(1500)).map_err(|_| CREDENTIAL)?;
            String::from_utf8(bytes)
                .map_err(|_| CREDENTIAL)?
                .trim()
                .to_owned()
        }
    };
    if key.trim().is_empty() || key.contains(['\n', '\r', '\0']) {
        return Err(CREDENTIAL);
    }
    Ok(key)
}

fn curl(key: String, seconds: u64) -> Command {
    let mut cmd = Command::new("/usr/bin/curl");
    cmd.env_clear().env("NACE_API_KEY", key).args([
        "-q",
        "--fail",
        "--silent",
        "--max-time",
        &seconds.to_string(),
        "--max-filesize",
        &MAX_REPLY.to_string(),
        "--proto",
        "=https",
        "--variable",
        "%NACE_API_KEY",
        "--expand-header",
        "Authorization: Bearer {{NACE_API_KEY}}",
        "--header",
        "Content-Type: application/json",
        "--data-binary",
        "@-",
        ENDPOINT,
    ]);
    cmd
}

pub fn request(payload: &Value, seconds: u64) -> Result<Value, &'static str> {
    let mut cmd = curl(key()?, seconds);
    let input = serde_json::to_vec(payload).map_err(|_| INVALID)?;
    let reply = capture(
        &mut cmd,
        &input,
        Duration::from_secs(seconds) + Duration::from_millis(500),
    )?;
    parse(&reply).map_err(|_| INVALID)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fixed_endpoint_no_key_in_arguments() {
        let cmd = curl("fake-key".to_owned(), 3);
        let args: Vec<_> = cmd.get_args().map(|a| a.to_str().unwrap()).collect();
        assert_eq!(args.first(), Some(&"-q"));
        assert_eq!(args.last(), Some(&ENDPOINT));
        assert!(args.contains(&"@-") && args.contains(&"=https"));
        assert!(!args.iter().any(|a| a.contains("fake-key")));
        assert_eq!(cmd.get_envs().count(), 1);
    }

    #[test]
    fn pipes_are_bounded_and_timed() {
        let timeout = Duration::from_secs(3);
        let data = vec![42; MAX_REPLY];
        assert_eq!(
            capture(&mut Command::new("/bin/cat"), &data, timeout).unwrap(),
            data
        );
        assert_eq!(
            capture(
                &mut Command::new("/bin/cat"),
                &vec![0; MAX_REPLY * 4],
                timeout
            ),
            Err(INVALID)
        );
        assert_eq!(
            capture(
                Command::new("/bin/sleep").arg("4"),
                &data,
                Duration::from_millis(50)
            ),
            Err("timeout")
        );
        for (code, reason) in [(28, "timeout"), (63, INVALID), (22, TRANSPORT)] {
            assert_eq!(
                capture(
                    Command::new("/bin/sh")
                        .arg("-c")
                        .arg(format!("exit {code}")),
                    b"",
                    timeout
                ),
                Err(reason)
            );
        }
    }
}
