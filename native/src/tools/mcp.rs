use super::runner::Channel;
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};

// One stdio session per grant. No server requests, notifications or pagination.
// https://modelcontextprotocol.io/specification/2025-06-18/basic/lifecycle
const VERSION: &str = "2025-06-18";

fn request(io: &mut Channel, id: u8, method: &str, params: Value) -> Result<Value> {
    io.send(&json!({"jsonrpc":"2.0","id":id,"method":method,"params":params}))?;
    let mut reply = io.receive()?;
    ensure!(
        reply.as_object().is_some_and(|o| o.len() == 3)
            && reply["jsonrpc"] == "2.0"
            && reply["id"] == id
            && reply["result"].is_object(),
        "Unexpected MCP response"
    );
    Ok(reply["result"].take())
}

fn initialized(result: &Value) -> Result<()> {
    let info = &result["serverInfo"];
    let tools = &result["capabilities"]["tools"];
    ensure!(
        result["protocolVersion"] == VERSION
            && info["name"].is_string()
            && info["version"].is_string()
            && tools.is_object()
            && tools.get("listChanged").is_none_or(Value::is_boolean),
        "MCP negotiation failed"
    );
    Ok(())
}

fn check_listing(result: &Value, operation: &str, arguments: &Value) -> Result<()> {
    ensure!(result.get("nextCursor").is_none(), "Paged MCP listing");
    let tools = result["tools"].as_array().context("Invalid MCP listing")?;
    let mut matches = tools.iter().filter(|t| t["name"] == operation);
    let tool = matches.next().context("Missing MCP operation")?;
    ensure!(
        matches.next().is_none()
            && tool["annotations"]["readOnlyHint"] == true
            && tool.get("outputSchema").is_none(),
        "Unsupported MCP operation"
    );

    // Match the complete closed schema, independent of the order of required keys.
    let args = arguments.as_object().context("Invalid MCP arguments")?;
    ensure!(
        !args.contains_key("inputs") && args.values().all(Value::is_string),
        "Invalid MCP arguments"
    );
    let mut properties =
        json!({"inputs":{"type":"object","additionalProperties":{"type":"string"}}});
    for key in args.keys() {
        properties[key] = json!({"type":"string"});
    }
    let schema = &tool["inputSchema"];
    let required = schema["required"]
        .as_array()
        .context("Missing MCP required keys")?;
    ensure!(
        schema.as_object().is_some_and(|o| o.len() == 4)
            && schema["type"] == "object"
            && schema["additionalProperties"] == false
            && schema["properties"] == properties
            && required.len() == args.len() + 1
            && required.iter().any(|k| k == "inputs")
            && args.keys().all(|key| required.iter().any(|k| k == key)),
        "MCP input schema mismatch"
    );
    Ok(())
}

pub(super) fn exchange(
    io: &mut Channel,
    operation: &str,
    arguments: &Value,
    inputs: &Value,
) -> Result<String> {
    let init = request(
        io,
        1,
        "initialize",
        json!({
            "protocolVersion": VERSION,
            "capabilities": {},
            "clientInfo": {"name":"omni-core", "version":env!("CARGO_PKG_VERSION")}
        }),
    )?;
    initialized(&init)?;
    io.send(&json!({"jsonrpc":"2.0","method":"notifications/initialized"}))?;
    check_listing(
        &request(io, 2, "tools/list", json!({}))?,
        operation,
        arguments,
    )?;

    let mut args = arguments.clone();
    args["inputs"] = inputs.clone();
    let result = request(
        io,
        3,
        "tools/call",
        json!({"name":operation,"arguments":args}),
    )?;
    io.close();
    ensure!(
        result.as_object().is_some_and(|o| o
            .keys()
            .all(|k| matches!(k.as_str(), "content" | "isError")))
            && result.get("isError").is_none_or(|e| e == false),
        "MCP tool failed"
    );
    let content = result["content"]
        .as_array()
        .context("Invalid MCP content")?;
    ensure!(
        content.len() == 1
            && content[0].as_object().is_some_and(|o| o.len() == 2)
            && content[0]["type"] == "text",
        "Expected one MCP text result"
    );
    Ok(content[0]["text"]
        .as_str()
        .context("Missing MCP text")?
        .to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn p12_tool_mcp_version_and_capability() {
        let valid = json!({
            "protocolVersion":"2025-06-18", "capabilities":{"tools":{}},
            "serverInfo":{"name":"fixture","version":"1"}
        });
        initialized(&valid).unwrap();
        for (field, value) in [
            ("protocolVersion", json!("2025-03-26")),
            ("capabilities", json!({})),
            ("capabilities", json!({"tools":true})),
            ("serverInfo", json!({"name":"fixture"})),
        ] {
            let mut invalid = valid.clone();
            invalid[field] = value;
            assert!(initialized(&invalid).is_err(), "{field}");
        }
    }

    #[test]
    fn p12_tool_mcp_exact_read_only_operation_and_schema() {
        let args = json!({"query":"checkout"});
        let valid = json!({"tools":[{
            "name":"search", "annotations":{"readOnlyHint":true},
            "inputSchema":{
                "type":"object","additionalProperties":false,
                "properties":{"query":{"type":"string"},"inputs":{"type":"object","additionalProperties":{"type":"string"}}},
                "required":["query","inputs"]
            }
        }]});
        let check = |listing: &Value| check_listing(listing, "search", &args);
        check(&valid).unwrap();
        for (path, value) in [
            ("/tools/0/name", json!("write")),
            ("/tools/0/annotations", json!({})),
            ("/tools/0/annotations/readOnlyHint", json!(false)),
            ("/tools/0/inputSchema/additionalProperties", json!(true)),
            (
                "/tools/0/inputSchema/properties/query/type",
                json!("number"),
            ),
            (
                "/tools/0/inputSchema/properties/inputs/additionalProperties",
                json!(true),
            ),
            ("/tools/0/inputSchema/required", json!(["query"])),
            ("/tools/0/inputSchema/required", json!(["query", "query"])),
        ] {
            let mut invalid = valid.clone();
            *invalid.pointer_mut(path).unwrap() = value;
            assert!(check(&invalid).is_err(), "{path}");
        }
        let tool = &valid["tools"][0];
        assert!(check(&json!({"tools":[tool,tool]})).is_err());
        assert!(check(&json!({"tools":[tool],"nextCursor":"more"})).is_err());
        assert!(
            check_listing(
                &valid,
                "search",
                &json!({"query":"checkout","inputs":"override"})
            )
            .is_err()
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn p12_tool_mcp_negotiates_one_call_and_rejects_unsolicited_or_invalid_results() {
        use crate::{
            tools::{plugin::fixture, runner},
            workspace::hash,
        };
        use std::sync::atomic::AtomicBool;
        let binary = fixture();
        let call = |query: &str| {
            runner::run(binary, &hash(binary), &AtomicBool::new(false), |io| {
                exchange(
                    io,
                    "search",
                    &json!({"query":query}),
                    &json!({"docs/checkout.md":"Checkout guide"}),
                )
            })
        };
        assert_eq!(call("checkout").unwrap(), "fixture excerpt");
        for query in [
            "wrong-id",
            "unsolicited",
            "bad-result",
            "tool-error",
            "multiple",
            "trailing",
            "oversized",
        ] {
            assert!(call(query).is_err(), "{query}");
        }
    }
}
