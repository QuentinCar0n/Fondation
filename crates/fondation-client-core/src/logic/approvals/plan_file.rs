//! A proposed plan as a file: "Copy to clipboard", "Download as markdown", "Save to workspace"
//! (`ProposedPlanCard`).

use crate::logic::swift;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PlanFile {
    /// `fix-the-cart.md`.
    pub name: String,
    /// The plan, with its title as a heading unless it starts with one.
    pub text: String,
}

#[uniffi::export]
pub fn plan_file(title: &str, markdown: &str) -> PlanFile {
    let mut base = String::new();
    for c in title.to_lowercase().chars() {
        let c = if swift::is_letter(c) || swift::is_number(c) {
            c
        } else {
            '-'
        };
        if c != '-' || !base.ends_with('-') {
            base.push(c);
        }
    }
    let base = match base.trim_matches('-') {
        "" => "plan",
        b => b,
    };
    PlanFile {
        name: format!("{base}.md"),
        text: if markdown.starts_with('#') {
            markdown.into()
        } else {
            format!("# {title}\n\n{markdown}")
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_plan_is_named_after_its_title() {
        let name = |t: &str| plan_file(t, "x").name;
        assert_eq!(name("Fix  the cart: v2!"), "fix-the-cart-v2.md");
        assert_eq!(name("Été à Paris"), "été-à-paris.md");
        assert_eq!(name("..."), "plan.md");
        assert_eq!(plan_file("T", "Do it").text, "# T\n\nDo it");
        assert_eq!(plan_file("T", "## Steps").text, "## Steps");
    }
}
