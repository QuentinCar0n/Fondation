//! The generated icon of a project without one (`ProjectIconStyle`): the same tile for a name on
//! every device.

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ProjectIconStyle {
    /// Gradient, 0xRRGGBB.
    pub top: u32,
    pub bottom: u32,
    /// Name of the SF Symbol; each app has its own drawing for it.
    pub symbol: String,
}

const GRADIENTS: [(u32, u32); 16] = [
    (0x6366F1, 0x4338CA),
    (0x3B82F6, 0x1D4ED8),
    (0x0EA5E9, 0x0369A1),
    (0x06B6D4, 0x0E7490),
    (0x14B8A6, 0x0F766E),
    (0x10B981, 0x047857),
    (0x22C55E, 0x15803D),
    (0xF59E0B, 0xB45309),
    (0xF97316, 0xC2410C),
    (0xEF4444, 0xB91C1C),
    (0xF43F5E, 0xBE123C),
    (0xEC4899, 0xBE185D),
    (0xD946EF, 0xA21CAF),
    (0xA855F7, 0x7E22CE),
    (0x8B5CF6, 0x6D28D9),
    (0x64748B, 0x334155),
];

const FALLBACKS: [&str; 16] = [
    "cube.fill",
    "shippingbox.fill",
    "bolt.fill",
    "leaf.fill",
    "star.fill",
    "flame.fill",
    "hexagon.fill",
    "diamond.fill",
    "atom",
    "puzzlepiece.fill",
    "paperplane.fill",
    "mountain.2.fill",
    "drop.fill",
    "moon.stars.fill",
    "seal.fill",
    "circle.hexagongrid.fill",
];

/// First group with a word of the name wins.
const KEYWORDS: [(&str, &str); 20] = [
    ("ios iphone mobile ipad", "iphone"),
    ("mac macos desktop", "macwindow"),
    ("web site www frontend landing", "globe"),
    ("api server backend daemon service", "server.rack"),
    ("health fit wellness medical care", "heart.fill"),
    ("doc docs note notes wiki blog book", "book.closed.fill"),
    ("game games play", "gamecontroller.fill"),
    ("data db sql database analytics", "cylinder.split.1x2.fill"),
    ("ai ml agent llm bot gpt model", "sparkles"),
    ("cli shell term terminal script scripts", "terminal.fill"),
    ("design ui ux art theme", "paintpalette.fill"),
    ("house home drive map maps geo", "house.fill"),
    ("music audio sound voice podcast", "music.note"),
    ("photo image camera video media", "camera.fill"),
    ("chat message messages mail inbox", "bubble.left.fill"),
    ("test tests lab labs experiment", "flask.fill"),
    ("infra cloud deploy ops devops k8s", "cloud.fill"),
    (
        "finance pay money bank billing shop store",
        "creditcard.fill",
    ),
    ("auth security pass vault secret lock", "lock.fill"),
    (
        "os kernel system core fondation foundation",
        "square.stack.3d.up.fill",
    ),
];

fn fnv1a(s: &str) -> u64 {
    s.bytes().fold(0xcbf2_9ce4_8422_2325, |h, b| {
        (h ^ u64::from(b)).wrapping_mul(0x0000_0100_0000_01B3)
    })
}

/// splitmix64: without it close names get the same tint.
fn mix(x: u64) -> u64 {
    let z = x.wrapping_add(0x9E37_79B9_7F4A_7C15);
    let z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
    let z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
    z ^ (z >> 31)
}

/// Words of a name, camelCase cut too, in lower case.
fn words(name: &str) -> Vec<String> {
    let mut out = vec![String::new()];
    let mut after_lower = false;
    for c in name.chars() {
        let word = c.is_alphanumeric();
        if !word || (c.is_uppercase() && after_lower) {
            out.push(String::new());
        }
        if word && let Some(last) = out.last_mut() {
            last.push(c);
        }
        after_lower = c.is_lowercase();
    }
    out.retain(|w| !w.is_empty());
    out.iter().map(|w| w.to_lowercase()).collect()
}

fn keyword_symbol(name: &str) -> Option<&'static str> {
    let words = words(name);
    let hit = |key: &str| {
        words.iter().any(|w| match key.len() {
            0..=3 => w == key,
            _ => w.starts_with(key),
        })
    };
    KEYWORDS
        .iter()
        .find(|(keys, _)| keys.split(' ').any(hit))
        .map(|(_, symbol)| *symbol)
}

#[uniffi::export]
pub fn project_icon_style(name: String) -> ProjectIconStyle {
    let h = mix(fnv1a(&name.to_lowercase()));
    let (top, bottom) = GRADIENTS[(h % 16) as usize];
    let symbol = keyword_symbol(&name).unwrap_or(FALLBACKS[((h >> 32) % 16) as usize]);
    ProjectIconStyle {
        top,
        bottom,
        symbol: symbol.into(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hashes_are_the_reference_ones() {
        assert_eq!(fnv1a(""), 0xcbf2_9ce4_8422_2325);
        assert_eq!(fnv1a("a"), 0xaf63_dc4c_8601_ec8c);
        // First output of splitmix64 seeded with 0.
        assert_eq!(mix(0), 0xE220_A839_7B1D_CDAF);
    }

    #[test]
    fn keywords_follow_their_order() {
        assert_eq!(words("FondationMac_app2"), ["fondation", "mac", "app2"]);
        assert_eq!(keyword_symbol("FondationMac"), Some("macwindow"));
        assert_eq!(keyword_symbol("webby"), None);
        assert_eq!(keyword_symbol("web-api"), Some("globe"));
        assert_eq!(keyword_symbol("servers"), Some("server.rack"));
    }

    #[test]
    fn a_name_has_one_tile_whatever_its_case() {
        assert_eq!(
            project_icon_style("Zebra".into()),
            project_icon_style("zebra".into())
        );
    }
}
