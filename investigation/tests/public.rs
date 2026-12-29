//! Exercise real binaries against disposable profiles. An invalid multi-line key
//! makes remote cases deterministic and prevents Keychain and network access.
use serde_json::{Value, json};
use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::time::Duration;
use tempfile::{TempDir, tempdir};
use wait_timeout::ChildExt;

const PROFILES: [&str; 3] = ["AGENTS.md", ".claude/CLAUDE.md", ".gemini/GEMINI.md"];
const ORIGINAL: &str =
    "Local edit\r\n- **Orchestrator only.** Keep this\r\n  - delegation is on\r\n";

fn wait(child: &mut std::process::Child, seconds: u64) -> std::process::ExitStatus {
    if let Some(status) = child.wait_timeout(Duration::from_secs(seconds)).unwrap() {
        return status;
    }
    let _ = child.kill();
    let _ = child.wait();
    panic!("child did not exit within {seconds} seconds");
}

fn bytes(mut stream: impl Read) -> Vec<u8> {
    let mut data = Vec::new();
    stream.read_to_end(&mut data).unwrap();
    data
}

struct Fixture {
    home: TempDir,
    binary: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let home = tempdir().unwrap();
        for profile in PROFILES {
            let path = home.path().join(profile);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(&path, ORIGINAL).unwrap();
            fs::set_permissions(&path, fs::Permissions::from_mode(0o640)).unwrap();
        }
        let binary = home
            .path()
            .join(".local/state/lookout-investigation/lookout-investigation");
        let fixture = Self { home, binary };
        fixture.control("install");
        fixture
    }
    fn control(&self, command: &str) -> String {
        let out = Command::new(env!("CARGO_BIN_EXE_lookout-control"))
            .args(command.split(' '))
            .env("HOME", self.home.path())
            .output()
            .unwrap();
        assert!(out.status.success(), "{:?}", out);
        String::from_utf8(out.stdout).unwrap()
    }
    fn command(&self) -> Command {
        let mut cmd = Command::new(&self.binary);
        cmd.env("HOME", self.home.path())
            .env("NACE_API_KEY", "invalid\nkey")
            .current_dir(self.home.path())
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        cmd
    }
    fn call(&self, flags: &[&str], input: &[u8], cwd: Option<&Path>, code: i32) -> Output {
        let mut cmd = self.command();
        if let Some(dir) = cwd {
            cmd.current_dir(dir);
        }
        let mut child = cmd.args(flags).spawn().unwrap();
        let mut stdin = child.stdin.take().unwrap();
        let out = std::thread::scope(|scope| {
            scope.spawn(move || {
                let _ = stdin.write_all(input);
            });
            let stdout = child.stdout.take().unwrap();
            let stderr = child.stderr.take().unwrap();
            let stdout = scope.spawn(move || bytes(stdout));
            let stderr = scope.spawn(move || bytes(stderr));
            let status = wait(&mut child, if flags[0] == "--local" { 20 } else { 10 });
            Output {
                status,
                stdout: stdout.join().unwrap(),
                stderr: stderr.join().unwrap(),
            }
        });
        assert_eq!(out.status.code(), Some(code), "{:?}", out);
        out
    }
    fn cli(&self, flag: &str, data: &Value, code: i32) -> Value {
        let out = self.call(&[flag], data.to_string().as_bytes(), None, code);
        serde_json::from_slice(&out.stdout).unwrap()
    }
}

/// Everything under a home directory, sorted by path.
fn tree(home: &Path) -> Vec<String> {
    let mut found = Vec::new();
    let mut folders = vec![home.to_path_buf()];
    while let Some(folder) = folders.pop() {
        for entry in fs::read_dir(folder).unwrap() {
            let path = entry.unwrap().path();
            if path.is_dir() {
                folders.push(path);
            } else {
                let name = path.strip_prefix(home).unwrap();
                found.push(name.to_str().unwrap().to_string());
            }
        }
    }
    found.sort();
    found
}

#[test]
fn clean_home_needs_no_profiles() {
    let home = tempdir().unwrap();
    let state = ".local/state/lookout-investigation";
    let binary = home.path().join(state).join("lookout-investigation");
    let app = Fixture { home, binary };
    let files = |names: &[&str]| {
        let expected: Vec<_> = names.iter().map(|name| format!("{state}/{name}")).collect();
        assert_eq!(tree(app.home.path()), expected);
    };
    assert_eq!(app.control("status"), "Disabled\n");
    files(&[]);
    app.control("install");
    app.control("start");
    assert_eq!(app.control("status"), "Enabled (tools only)\n");
    files(&["ENABLED", "control.lock", "lookout-investigation"]);
    let tools = app.cli("--tools", &Value::Null, 0);
    assert_eq!(tools.as_array().unwrap().len(), 3);
    let plan = app.cli("--plan", &json!({"question":"Why?","scope":"test"}), 0);
    assert_eq!(plan["next_reads"][0], "failure_log");

    for args in [
        &["start", "--profiles"][..],
        &["start", "--profile"],
        &["start --profiles"],
        &["status", "--profiles"],
        &["start", "--profiles", "--profiles"],
        &[],
    ] {
        let out = Command::new(env!("CARGO_BIN_EXE_lookout-control"))
            .args(args)
            .env("HOME", app.home.path())
            .output()
            .unwrap();
        assert_eq!(out.status.code(), Some(2), "{args:?}");
        let error = String::from_utf8(out.stderr).unwrap();
        let reason = if args == ["start", "--profiles"] {
            "Missing profile."
        } else {
            "Usage: lookout-control"
        };
        assert!(error.contains(reason), "{args:?}: {error}");
        assert_eq!(app.control("status"), "Enabled (tools only)\n");
    }

    app.control("stop");
    app.control("stop");
    app.control("stop --profiles");
    assert_eq!(app.control("status"), "Disabled\n");
    assert_eq!(app.cli("--tools", &Value::Null, 0), json!([]));
    files(&["control.lock", "lookout-investigation"]);
}

#[test]
fn migration_and_switch_apply_to_an_open_server() {
    let app = Fixture::new();
    assert_eq!(app.cli("--tools", &Value::Null, 0), json!([]));
    app.call(&["--plan"], b"{}", None, 2);
    app.control("start --profiles");
    let legacy = PROFILES.map(|name| {
        let path = app.home.path().join(name);
        let rules = fs::read_to_string(&path).unwrap();
        assert_eq!(
            rules
                .matches("~/.local/state/lookout-investigation/lookout-investigation")
                .count(),
            2
        );
        let old = rules.replace(
            "~/.local/state/lookout-investigation/lookout-investigation",
            "python3 -IB ~/.local/state/lookout-investigation/investigate.py",
        );
        fs::write(&path, old).unwrap();
        rules
    });
    app.control("start --profiles");
    assert!(
        app.control("status")
            .contains("Enabled (3/3 lead profiles, 3/3 Drex profiles)")
    );
    for (name, native) in PROFILES.iter().zip(legacy) {
        assert_eq!(
            fs::read_to_string(app.home.path().join(name)).unwrap(),
            native
        );
    }
    let mut child = app.command().arg("--mcp").spawn().unwrap();
    let mut input = child.stdin.take().unwrap();
    let output = BufReader::new(child.stdout.take().unwrap());
    let (send, lines) = std::sync::mpsc::channel();
    let reader = std::thread::spawn(move || {
        for line in output.lines() {
            if send.send(line.unwrap()).is_err() {
                break;
            }
        }
    });
    writeln!(input, "{{\"method\":\"notifications/initialized\"}}").unwrap();
    let mut rpc = |method: &str, params: Value| {
        writeln!(
            input,
            "{}",
            json!({"jsonrpc":"2.0","method":method,"params":params,"id":4})
        )
        .unwrap();
        let line = lines
            .recv_timeout(Duration::from_secs(5))
            .expect("MCP response not flushed");
        let v: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(v["id"], 4);
        v
    };
    let info = rpc("initialize", json!({"protocolVersion":"2025-06-18"}));
    assert_eq!(info["result"]["protocolVersion"], "2025-06-18");
    assert_eq!(
        info["result"]["serverInfo"]["version"],
        env!("CARGO_PKG_VERSION")
    );
    let schemas = rpc("tools/list", Value::Null)["result"]["tools"].take();
    assert_eq!(schemas, app.cli("--tools", &Value::Null, 0));
    let names: Vec<_> = schemas
        .as_array()
        .unwrap()
        .iter()
        .map(|s| {
            assert_eq!(s["annotations"]["readOnlyHint"], true);
            s["name"].as_str().unwrap()
        })
        .collect();
    assert_eq!(names, ["lookout_investigate", "drex_decide", "drex_rank"]);
    let params =
        json!({"name":"lookout_investigate","arguments":{"question":"Why?","scope":"test"}});
    let ok = rpc("tools/call", params.clone());
    let result: Value =
        serde_json::from_str(ok["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(
        result["next_reads"],
        json!(["failure_log", "test_definition", "implementation"])
    );
    for flag in ["--local", "install", "start", "stop", "execute"] {
        assert_eq!(
            rpc("tools/call", json!({"name":flag}))["error"]["code"],
            -32601
        );
    }
    assert_eq!(rpc("ping", json!([]))["error"]["code"], -32602);
    app.control("stop");
    assert_eq!(rpc("tools/list", Value::Null)["result"]["tools"], json!([]));
    assert_eq!(rpc("tools/call", params)["result"]["isError"], true);
    drop(input);
    assert!(wait(&mut child, 3).success());
    reader.join().unwrap();
    for name in PROFILES {
        let path = app.home.path().join(name);
        assert_eq!(fs::read_to_string(&path).unwrap(), ORIGINAL);
        assert_eq!(path.metadata().unwrap().permissions().mode() & 0o777, 0o640);
    }
}

#[test]
fn private_errors_recover_at_the_next_line() {
    let app = Fixture::new();
    app.control("start");
    let mut input = "x".repeat(8 * 1024 * 1024 + 1024);
    input.push_str("\n{\"arguments\":\"canary\",\"arguments\":2}\n{\n");
    for bad in [
        "NaN",
        "Infinity",
        "-Infinity",
        "1e999",
        "-1e999",
        &"9".repeat(4301),
    ] {
        input.push_str(&format!("{{\"method\":\"ping\",\"id\":{bad}}}\n"));
    }
    input.push_str("{\"method\":\"ping\",\"id\":77}\n");
    let out = app.call(&["--mcp"], input.as_bytes(), None, 0);
    let text = String::from_utf8(out.stdout).unwrap();
    assert!(!text.contains("canary") && out.stderr.is_empty());
    let rows: Vec<Value> = text
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    assert_eq!(rows.len(), 10);
    assert!(rows[..9].iter().all(|r| r["error"]["code"] == -32700));
    assert!(
        rows[0]["error"]["message"]
            .as_str()
            .unwrap()
            .contains("8 MiB")
    );
    assert_eq!(rows[9], json!({"jsonrpc":"2.0","id":77,"result":{}}));
    for raw in [
        input.as_str(),
        r#"{"question":"canary","path":"/"}"#,
        r#"{"question":"why?","scope":"canary"}"#,
    ] {
        let out = app.call(&["--plan"], raw.as_bytes(), None, 2);
        assert!(out.stdout.is_empty() && !String::from_utf8_lossy(&out.stderr).contains("canary"));
    }
}

#[test]
fn unavailable_predictions_are_distinct_from_local_ordering() {
    let app = Fixture::new();
    app.control("start");
    for (flag, data) in [
        (
            "--decide",
            json!({"state":"No retry", "questions":{"retry":{"type":"noul","instructions":"Retried?"}}}),
        ),
        (
            "--rank",
            json!({"question":"Which?", "candidates":{"x":"test","y":"log"}}),
        ),
    ] {
        let error = app.cli(flag, &data, 3);
        assert_eq!(error["method"], "unavailable");
        assert_eq!(error["reason"], "credential_unavailable");
        assert!(error.get("answers").is_none() && error.get("ranking").is_none());
    }
    let plan = app.cli("--plan", &json!({"question":"Why did CI fail?"}), 0);
    assert_eq!(plan["method"], "fallback");
    assert_eq!(plan["reason"], "credential_unavailable");
    assert_eq!(plan["next_reads"][0], "current_revision");
    assert_eq!(plan["next_reads"][1], "checks");
}

#[test]
fn local_command_keeps_named_lines_in_long_logs() {
    let app = Fixture::new();
    let p = app.home.path().join("project");
    fs::create_dir_all(p.join("src")).unwrap();
    fs::create_dir_all(p.join("tests")).unwrap();
    fs::write(
        p.join("src/orders.ts"),
        "export function total(){\n  return 16;\n}\n",
    )
    .unwrap();
    fs::write(
        p.join("tests/orders.test.ts"),
        "test('orders', () => {\n expect(total()).toBe(15);\n});",
    )
    .unwrap();
    app.control("start");
    let trace =
        "\nAssertionError: 16 != 15\n    at tests/orders.test.ts:2:3\n    at src/orders.ts:2:1\n";
    for noise in [String::new(), "INFO café received request\n".repeat(7500)] {
        let out = app.call(
            &["--local", "Why is the total wrong?"],
            format!("{noise}{trace}{noise}").as_bytes(),
            Some(&p),
            0,
        );
        let result: Value = serde_json::from_slice(&out.stdout).unwrap();
        assert_eq!(result["input_truncated"], !noise.is_empty());
        assert_eq!(
            result["batches"][0],
            json!({"method":"rules","reads":["tests/orders.test.ts","src/orders.ts"]})
        );
        assert!(
            result["evidence"]["src/orders.ts"]
                .as_str()
                .unwrap()
                .contains("return 16")
        );
    }
}

#[test]
fn maximum_escaped_catalog_fits_a_single_request() {
    let app = Fixture::new();
    app.control("start");
    let keys: Vec<_> = (0..64)
        .map(|i| format!("r{i:02}{}", "x".repeat(61)))
        .collect();
    let data = json!({
        "scope":"custom",
        "question":"🍎".repeat(2400),
        "choices":keys.iter().enumerate().map(|(i,key)|json!({"id":key,"description":"🍎".repeat(240),"requires":&keys[..i]})).collect::<Vec<_>>(),
        "observations":keys.iter().map(|key|json!({"id":key,"text":"🍎".repeat(6000)})).collect::<Vec<_>>(),
        "required":keys,
    });
    let input=json!({"jsonrpc":"2.0","method":"tools/call","id":1,"params":{"name":"lookout_investigate","arguments":data}})
        .to_string().replace('🍎',r"\ud83c\udf4e").replace(&"x".repeat(61),&r"\u0078".repeat(61));
    assert!(input.len() > 5_000_000);
    let out = app.call(&["--mcp"], input.as_bytes(), None, 0);
    let row: Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(row["result"]["isError"], false);
    let result: Value =
        serde_json::from_str(row["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(result["catalog"].as_object().unwrap().len(), 64);
    assert_eq!(result["missing"], json!([]));
}
