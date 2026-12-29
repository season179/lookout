//! One JSON-RPC request per line. Bad requests must not poison the next call.
use crate::{MAX_INPUT, Runtime, TOO_LARGE, TOOLS, json::parse};
use serde_json::{Value, json};
use std::io::{self, BufRead, Read, Write};

fn error(id: &Value, code: i32, message: &str) -> Value {
    json!({"jsonrpc":"2.0", "id":id, "error":{"code":code,"message":message}})
}

fn dispatch(runtime: &Runtime, req: &Value) -> Option<Value> {
    let id = req.get("id")?; // Notifications have no response.
    let params = &req["params"];
    if !params.is_null() && !params.is_object() {
        return Some(error(id, -32602, "Invalid parameters"));
    }
    let result = match req["method"].as_str() {
        Some("initialize") => {
            let version = params["protocolVersion"]
                .as_str()
                .filter(|v| matches!(*v, "2024-11-05" | "2025-03-26" | "2025-06-18"))
                .unwrap_or("2025-11-25");
            json!({"protocolVersion":version, "capabilities":{"tools":{}},
                "serverInfo":{"name":env!("CARGO_PKG_NAME"),"version":env!("CARGO_PKG_VERSION")}})
        }
        Some("ping") => json!({}),
        Some("tools/list") => json!({"tools":runtime.list()}),
        Some("tools/call")
            if TOOLS
                .as_array()?
                .iter()
                .any(|tool| tool["name"] == params["name"]) =>
        {
            let (failed, text) =
                match runtime.invoke(params["name"].as_str()?, &params["arguments"]) {
                    Ok(v) => (v["method"] == "unavailable", v.to_string()),
                    Err(e) => (true, e.to_owned()),
                };
            json!({"content":[{"type":"text","text":text}],"isError":failed})
        }
        _ => return Some(error(id, -32601, "Unknown method or tool")),
    };
    Some(json!({"jsonrpc":"2.0","id":id,"result":result}))
}

pub fn serve(runtime: &Runtime, mut input: impl BufRead, mut out: impl Write) -> io::Result<()> {
    let mut line = Vec::new();
    loop {
        line.clear();
        let n = input
            .by_ref()
            .take(MAX_INPUT as u64 + 1)
            .read_until(b'\n', &mut line)?;
        if n == 0 {
            return Ok(());
        }
        let response = if n > MAX_INPUT {
            if !line.ends_with(b"\n") {
                input.skip_until(b'\n')?;
            }
            Some(error(&Value::Null, -32700, TOO_LARGE))
        } else {
            match parse(&line) {
                Ok(request) => dispatch(runtime, &request),
                Err(e) => Some(error(&Value::Null, -32700, &e)),
            }
        };
        if let Some(response) = response {
            writeln!(out, "{response}")?;
            out.flush()?;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::transport::MODEL;
    use std::fs;

    #[test]
    fn direct_tools_check_arguments_before_sending_and_return_validated_results() {
        let temp = tempfile::tempdir().unwrap();
        let switch = temp.path().join("ENABLED");
        let runtime = Runtime {
            switch: switch.clone(),
            request: &|payload, seconds| {
                assert_eq!(seconds, 10);
                assert_eq!(payload["model"], MODEL);
                let mut answers = json!({});
                for (id, _) in payload["questions"].as_object().unwrap() {
                    answers[id] = json!({"type":"noul","noul":0.85,"confidence":0.9});
                }
                Ok(json!({"model":MODEL,"answers":answers,"usage":{"input_tokens":9}}))
            },
        };
        let call = |name: &str, args: Value| {
            let line =
                json!({"method":"tools/call","id":"test","params":{"name":name,"arguments":args}});
            dispatch(&runtime, &line).unwrap()["result"].take()
        };
        let rank = json!({"question":"Where?","candidates":{"z":"first","a":"second"}});
        let decide = json!({"state":"A test failed","questions":{"failed":{"type":"noul","instructions":"Did it fail?"}}});
        assert_eq!(call("drex_rank", rank.clone())["isError"], true);
        fs::write(&switch, "").unwrap();
        for (name, input) in [("drex_decide", decide), ("drex_rank", rank)] {
            let rejected = call(name, json!({"canary":"secret"}));
            assert_eq!(rejected["isError"], true);
            assert!(!rejected.to_string().contains("secret"));
            let result = call(name, input);
            assert_eq!(result["isError"], false);
            let out: Value =
                serde_json::from_str(result["content"][0]["text"].as_str().unwrap()).unwrap();
            assert_eq!(out["method"], "drex");
            assert_eq!(out["usage"]["input_tokens"], 9);
            if name == "drex_rank" {
                assert_eq!(out["ranking"][0]["id"], "z");
                assert_eq!(out["ranking"][1]["id"], "a");
            } else {
                assert_eq!(out["answers"]["failed"]["noul"], 0.85);
            }
        }
    }
}
