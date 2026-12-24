//! The twelve `fondation-computer` tools (SPEC section 2.3): names, descriptions, input
//! schemas and whether each one is an action.

use serde_json::{Value, json};

use crate::model::SCREENSHOT_WIDTH;

/// Literal of [`AX_FIRST_RULE`], so the tool descriptions can `concat!` it.
macro_rules! ax_first_rule {
    () => {
        "Prefer ax_press and ax_set_value, which act without taking the mouse. Use click, type, key and drag only when the element cannot be reached through the accessibility tree."
    };
}

/// Rule given to the model in the descriptions of the pointer and keyboard tools.
pub const AX_FIRST_RULE: &str = ax_first_rule!();

/// One tool of the `fondation-computer` MCP server.
#[derive(Debug, Clone, PartialEq)]
pub struct ToolSpec {
    pub name: &'static str,
    pub description: &'static str,
    pub input_schema: Value,
    pub is_action: bool,
}

const SCREENSHOT_DESC: &str = "Capture the whole screen, one display or one window, scaled down to 1280 pixels wide unless `width` says otherwise. Apps that are never captured are left out. Coordinates for click, scroll and drag are pixels of the last capture returned.";
const AX_TREE_DESC: &str = "Read the accessibility tree of an app (bundle ID) or of the frontmost window, pruned: role, title, value, stable element ID and frame of each element. Password field values are masked. Use the element IDs with ax_press and ax_set_value.";
const APP_LIST_DESC: &str =
    "List the open apps, the frontmost app and their windows (with window IDs).";
const AX_PRESS_DESC: &str =
    "Press an element given by its ID from ax_tree, without moving the pointer.";
const AX_SET_VALUE_DESC: &str =
    "Set the value of a field given by its ID from ax_tree, without the keyboard.";
const CLICK_DESC: &str = concat!(
    "Click at a point of the last capture (pixels of the scaled image): single or double, left or right button. ",
    ax_first_rule!()
);
const TYPE_DESC: &str = concat!(
    "Type text into the focused element with the keyboard, at most 2000 characters per call. ",
    ax_first_rule!()
);
const KEY_DESC: &str = concat!(
    "Press a key or a shortcut, written like `cmd+s` or `return`. Several steps separated by \
     spaces (`cmd+a delete`) are pressed in order, at most 8 per call. Unless the bot has Full \
     access, only one step per call runs without the user's approval, and only a character, \
     a plain key (`return`, `tab`, `escape`, `delete`, arrows, `home`, `end`, `pageup`, \
     `pagedown`, `space`) or `cmd+a/c/v/x/z/f/s` or `cmd+shift+z`. Put an app switch in its \
     own call. Shortcuts that log out, lock, restart or shut down the Mac are always refused; \
     screenshot shortcuts are refused unless the bot has Full access (use `screenshot`). ",
    ax_first_rule!()
);
const SCROLL_DESC: &str = "Scroll by `dx`, `dy` lines (mouse wheel notches) at a point of the last capture (pixels of the scaled image). Positive `dy` scrolls down, positive `dx` scrolls right.";
const DRAG_DESC: &str = concat!(
    "Drag from one point to another (pixels of the last capture's scaled image). ",
    ax_first_rule!()
);
const APP_OPEN_DESC: &str = "Open or activate an app by bundle ID, or open a file by absolute path. Give `bundleId`, `path` or both.";
const WINDOW_FOCUS_DESC: &str =
    "Bring a window to the front, by window ID from app_list, or by app (bundle ID) and title.";

fn object(properties: Value, required: &[&str]) -> Value {
    json!({ "type": "object", "properties": properties, "required": required })
}

fn spec(name: &'static str, description: &'static str, input_schema: Value) -> ToolSpec {
    ToolSpec {
        name,
        description,
        input_schema,
        is_action: crate::policy::is_action(name),
    }
}

/// The twelve tools, in the order of the SPEC table.
pub fn computer_tool_specs() -> Vec<ToolSpec> {
    let num = |d: &str| json!({ "type": "number", "description": d });
    let app = json!({ "type": "string", "description": "Bundle ID, like com.apple.Notes." });
    let element = json!({ "type": "string", "description": "Element ID from ax_tree." });
    let window = json!({ "type": "integer", "description": "Window ID from app_list." });
    vec![
        spec(
            "screenshot",
            SCREENSHOT_DESC,
            object(
                json!({
                    "display": { "type": "integer", "description": "Display index, 0 for the main display." },
                    "windowId": window,
                    "app": app,
                    "width": { "type": "integer", "description": "Width of the returned image in pixels.", "default": SCREENSHOT_WIDTH },
                }),
                &[],
            ),
        ),
        spec(
            "ax_tree",
            AX_TREE_DESC,
            object(
                json!({
                    "app": app,
                    "maxDepth": { "type": "integer", "description": "Deepest level returned." },
                }),
                &[],
            ),
        ),
        spec("app_list", APP_LIST_DESC, object(json!({}), &[])),
        spec(
            "ax_press",
            AX_PRESS_DESC,
            object(json!({ "elementId": element }), &["elementId"]),
        ),
        spec(
            "ax_set_value",
            AX_SET_VALUE_DESC,
            object(
                json!({ "elementId": element, "value": { "type": "string", "description": "New value." } }),
                &["elementId", "value"],
            ),
        ),
        spec(
            "click",
            CLICK_DESC,
            object(
                json!({
                    "x": num("Horizontal pixel in the last capture."),
                    "y": num("Vertical pixel in the last capture."),
                    "button": { "type": "string", "enum": ["left", "right"], "default": "left" },
                    "count": { "type": "integer", "enum": [1, 2], "default": 1, "description": "2 for a double click." },
                }),
                &["x", "y"],
            ),
        ),
        spec(
            "type",
            TYPE_DESC,
            object(
                json!({ "text": { "type": "string", "description": "Text to type." } }),
                &["text"],
            ),
        ),
        spec(
            "key",
            KEY_DESC,
            object(
                json!({ "keys": { "type": "string", "description": "Key or shortcut, like cmd+s or return." } }),
                &["keys"],
            ),
        ),
        spec(
            "scroll",
            SCROLL_DESC,
            object(
                json!({
                    "x": num("Horizontal pixel in the last capture."),
                    "y": num("Vertical pixel in the last capture."),
                    "dx": num("Horizontal scroll amount."),
                    "dy": num("Vertical scroll amount."),
                }),
                &["x", "y", "dx", "dy"],
            ),
        ),
        spec(
            "drag",
            DRAG_DESC,
            object(
                json!({
                    "fromX": num("Start, horizontal pixel."),
                    "fromY": num("Start, vertical pixel."),
                    "toX": num("End, horizontal pixel."),
                    "toY": num("End, vertical pixel."),
                }),
                &["fromX", "fromY", "toX", "toY"],
            ),
        ),
        spec(
            "app_open",
            APP_OPEN_DESC,
            object(
                json!({
                    "bundleId": app,
                    "path": { "type": "string", "description": "Absolute path of a file or app." },
                }),
                &[],
            ),
        ),
        spec(
            "window_focus",
            WINDOW_FOCUS_DESC,
            object(
                json!({
                    "windowId": window,
                    "app": app,
                    "title": { "type": "string", "description": "Window title." },
                }),
                &[],
            ),
        ),
    ]
}

/// The specs as `tools/list` gives them; the reads of the screen say that they only read.
pub(crate) fn listed(specs: impl Iterator<Item = ToolSpec>) -> Vec<Value> {
    specs
        .map(|s| {
            let mut tool = json!({
                "name": s.name,
                "description": s.description,
                "inputSchema": s.input_schema,
            });
            if !crate::policy::is_action(tool["name"].as_str().unwrap_or_default()) {
                tool["annotations"] = json!({ "readOnlyHint": true });
            }
            tool
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::policy::{READ_TOOLS, is_action};

    const SPEC_ORDER: [&str; 12] = [
        "screenshot",
        "ax_tree",
        "app_list",
        "ax_press",
        "ax_set_value",
        "click",
        "type",
        "key",
        "scroll",
        "drag",
        "app_open",
        "window_focus",
    ];

    fn spec(name: &str) -> ToolSpec {
        computer_tool_specs()
            .into_iter()
            .find(|s| s.name == name)
            .unwrap_or_else(|| panic!("missing tool {name}"))
    }

    fn required(s: &ToolSpec) -> Vec<&str> {
        s.input_schema["required"]
            .as_array()
            .map(|a| a.iter().filter_map(Value::as_str).collect())
            .unwrap_or_default()
    }

    #[test]
    fn twelve_tools_in_spec_order() {
        let names: Vec<_> = computer_tool_specs().iter().map(|s| s.name).collect();
        assert_eq!(names, SPEC_ORDER);
    }

    #[test]
    fn action_flags_match_spec_table() {
        let specs = computer_tool_specs();
        assert_eq!(specs.len(), 12);
        for s in specs {
            assert_eq!(s.is_action, !READ_TOOLS.contains(&s.name), "{}", s.name);
            assert_eq!(s.is_action, is_action(s.name), "{}", s.name);
        }
    }

    #[test]
    fn descriptions_prefer_ax_tools() {
        assert!(!AX_FIRST_RULE.is_empty());
        for name in ["click", "type", "key", "drag"] {
            assert!(spec(name).description.contains(AX_FIRST_RULE), "{name}");
        }
        assert!(spec("screenshot").description.contains("1280"));
        // The limits the daemon enforces are told to the model.
        let type_limit = crate::computer::MAX_TYPE_CHARS.to_string();
        assert!(spec("type").description.contains(&type_limit));
        let key_limit = format!("at most {} per call", crate::policy::MAX_KEY_STEPS);
        assert!(spec("key").description.contains(&key_limit));
        assert!(spec("key").description.contains("always refused"));
    }

    #[test]
    fn schemas_are_objects_with_required() {
        for s in computer_tool_specs() {
            assert_eq!(s.input_schema["type"], "object", "{}", s.name);
            assert!(s.input_schema["properties"].is_object(), "{}", s.name);
            for r in required(&s) {
                assert!(
                    s.input_schema["properties"].get(r).is_some(),
                    "{} requires undeclared {r}",
                    s.name
                );
            }
        }
        assert_eq!(required(&spec("ax_press")), ["elementId"]);
        assert_eq!(required(&spec("ax_set_value")), ["elementId", "value"]);
        assert_eq!(required(&spec("click")), ["x", "y"]);
        assert_eq!(required(&spec("type")), ["text"]);
        assert_eq!(required(&spec("key")), ["keys"]);
        assert_eq!(required(&spec("scroll")), ["x", "y", "dx", "dy"]);
        assert_eq!(required(&spec("drag")), ["fromX", "fromY", "toX", "toY"]);
        assert!(required(&spec("screenshot")).is_empty());
        assert!(required(&spec("app_list")).is_empty());
        assert_eq!(
            spec("screenshot").input_schema["properties"]["width"]["default"],
            1280
        );
        assert_eq!(
            spec("click").input_schema["properties"]["button"]["enum"],
            serde_json::json!(["left", "right"])
        );
    }

    /// Codex adds no card of its own for these tools in Supervised mode: the policy must ask for
    /// each, and know no other action.
    #[test]
    fn supervised_asks_for_every_action_codex_leaves_to_the_policy() {
        use crate::{BotMode, ComputerCall, ComputerState, Decision, decide, is_action};
        use fondation_providers::session_mcp::COMPUTER_ACTIONS;
        let mut supervised = crate::test_support::test_bot("b1", "t1");
        supervised.mode = BotMode::Supervised;
        for tool in COMPUTER_ACTIONS {
            let call = ComputerCall {
                tool: tool.into(),
                args: json!({ "keys": "a" }),
                target_app: Some("com.apple.Notes".into()),
                ..Default::default()
            };
            let decision = decide(&supervised, &call, &ComputerState::default());
            assert_eq!(decision, Decision::AskCard, "{tool}");
        }
        let mut specs: Vec<String> = computer_tool_specs()
            .iter()
            .map(|s| s.name.to_string())
            .filter(|n| is_action(n))
            .collect();
        specs.sort();
        let mut named = COMPUTER_ACTIONS.map(String::from).to_vec();
        named.sort();
        assert_eq!(specs, named);
    }
}
