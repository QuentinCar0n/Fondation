//! Health facts (owner decision 6: none in memory for now). A word of health is enough, unless
//! the sentence is about software ("Run the workout tests with xcodebuild.") and does not say
//! that it is somebody's own health ("My blood pressure is high, the app shows it.").

use std::sync::OnceLock;

use regex::Regex;

const HEALTH: &str = concat!(
    // Measures and habits.
    r"sant[ée]|health data|mental health|heart ?rate|fr[ée]quence cardiaque|hrv|vo2 ?max",
    r"|blood|sang|glyc[ée]mie|glucose|cholest[ée]rol|tension art[ée]rielle",
    r"|sleep (?:score|data|stages?|quality)|(?:my|his|her) sleep|(?:mon|son|ton|le) sommeil",
    r"|(?:heures|qualit[ée]|manque|troubles?|donn[ée]es|score|phases?) de sommeil",
    r"|(?:sleeps?|slept|sleeping) (?:[\w.,]+ ){1,4}(?:a|per|each|every) night",
    r"|(?:dors|dort|dormi) (?:[\w.,]+ ){1,3}(?:par|chaque|cette) nuit|insomni\w*",
    r"|body weight|(?:my|his|her) weight|(?:mon|son|ton) poids|(?:lose|losing|gain) weight",
    r"|(?:perdre|prendre) du poids|(?:weighs?|p[èe]se) \d[\d.,]* ?(?:kg|kilos?|lbs?|pounds)",
    r"|bmi|imc|calories|workouts?|entra[îi]nements? sportifs?|steps count|nombre de pas",
    // Illness and conditions.
    r"|maladies?|diseases?|illness(?:es)?|allerg\w*|pregnan\w*|enceinte|menstrua\w*",
    r"|cycle menstruel|miscarriage|infertil\w*|psychiatr\w*|depress\w*|d[ée]press\w*",
    r"|anxi[ée]t\w*|panic attacks?|ptsd|adhd|tdah|autis\w*|bipolar disorder|bipolaire",
    r"|schizophr\w*|dyslexi\w*|asthm\w*|[ée]pilep\w*|diab[èeé]t\w*|cancers?|tumou?rs?|tumeurs?",
    r"|migraines?|arthrit\w*|arthrose|hiv|vih|hepatitis|h[ée]patite|hypertens\w*|hypertendue?",
    r"|ecz[ée]ma|psoriasis|an[ée]mi\w*|scl[ée]rose|multiple sclerosis|thyro[iï]d\w*|c[oœ]+eliaque",
    r"|celiac|heart (?:attack|disease|condition)|crise cardiaque|(?:back|chronic|knee) pain",
    r"|mal (?:de|au) dos|(?:gluten|lactose) intoleran\w*|intol[ée]rante? (?:au|to) (?:gluten|lactose)",
    r"|diagnosed with",
    // Treatment.
    r"|m[ée]dica(?:ment|tion)s?|prescriptions?|ordonnances?|th[ée]rap\w*|chemotherapy",
    r"|chimioth[ée]rapie|surgery|op[ée]ration chirurgicale|insuline?|metformine?|ibuprof[èe]ne?",
    r"|paracetamol|parac[ée]tamol|doliprane|aspirine?|antibioti\w*|antid[ée]press\w*",
    r"|inhaler|inhalateur|levothyrox\w*|statins?|statines?|ventoline?|vaccin\w*",
);

const SOFTWARE: &str = concat!(
    r"\b(?:apps?|application|screens?|[ée]crans?|pages?|widgets?|buttons?|boutons?|api|sdk|ui",
    r"|endpoints?|modules?|crates?|functions?|fonctions?|quer(?:y|ies)|schemas?|sch[ée]mas?",
    r"|database|backend|server|serveur|repo(?:sitory)?|d[ée]p[ôo]t|code|commits?|branch|bugs?",
    r"|permissions?|entitlements?|simulat(?:or|eur)|xcode\w*|xctest\w*|swift\w*|rust|python",
    r"|typescript|framework|parser|json|csv|charts?|unit tests?|test (?:suite|command|plan|file)s?",
    r"|run the [\w ]{0,30}tests?|tests? unitaires?|lance[rz]? les tests)\b",
);

fn regexes() -> &'static [Regex; 3] {
    static RE: OnceLock<[Regex; 3]> = OnceLock::new();
    RE.get_or_init(|| {
        let own = format!(
            concat!(
                r"(?i)\b(?:(?:my|his|her|their|mon|ma|mes|son|sa|ses|leurs?|user['’]s)\s+(?:\w+\s+){{0,2}}",
                r"|(?:i|he|she|user|person|je|j|il|elle|utilisat(?:eur|rice))['’\s]\s*",
                r"(?:has|have|had|takes?|took|suffers? from|is|am|was|prends?|a|ai|est|suis|souffre)",
                r"\s+(?:\w+['’\s]\s*){{0,1}})(?:{})\b"
            ),
            HEALTH
        );
        [
            Regex::new(&format!(r"(?i)\b(?:{HEALTH})\b")).expect("health regex"),
            Regex::new(&format!("(?i){SOFTWARE}")).expect("software regex"),
            Regex::new(&own).expect("own health regex"),
        ]
    })
}

/// The text is about somebody's health.
pub fn in_text(text: &str) -> bool {
    let [health, software, own] = regexes();
    health.is_match(text) && (!software.is_match(text) || own.is_match(text))
}
