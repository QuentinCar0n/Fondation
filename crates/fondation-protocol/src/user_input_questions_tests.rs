use super::*;
use std::collections::BTreeMap;

fn q(id: &str, multi: bool) -> UserInputQuestion {
    UserInputQuestion {
        id: id.into(),
        question: format!("{id}?"),
        options: ["A", "B", "C"]
            .iter()
            .map(|l| UserInputOption {
                label: (*l).into(),
                ..Default::default()
            })
            .collect(),
        multi_select: multi,
        ..Default::default()
    }
}

fn answers(v: &[(&str, UserInputAnswer)]) -> BTreeMap<String, UserInputAnswer> {
    v.iter()
        .map(|(k, a)| ((*k).to_string(), a.clone()))
        .collect()
}

/// T3 `buildPendingUserInputAnswers` : choix multiple, minimum, choix simple, texte libre.
#[test]
fn answers_follow_t3_rules() {
    let mut multi = q("m", true);
    multi.min_selections = Some(2);
    let single = q("s", false);
    let qs = vec![multi.clone(), single.clone()];
    let ch = |v: &[&str]| UserInputAnswer::Choices(v.iter().map(|s| s.to_string()).collect());
    let txt = |s: &str| UserInputAnswer::Text(s.into());
    assert!(
        validate_user_input_answers(&qs, &answers(&[("m", ch(&["A", "B"])), ("s", txt("C"))]))
            .is_ok()
    );
    assert_eq!(
        validate_user_input_answers(&qs, &answers(&[("m", ch(&["A"])), ("s", txt("C"))])),
        Err(UserInputAnswerError::TooFewSelections {
            question_id: "m".into(),
            min: 2
        })
    );
    assert_eq!(
        validate_user_input_answers(&qs, &answers(&[("m", ch(&["A", "Z"])), ("s", txt("C"))])),
        Err(UserInputAnswerError::Invalid("m".into()))
    );
    assert_eq!(
        validate_user_input_answers(
            &qs,
            &answers(&[("m", ch(&["A", "B"])), ("s", ch(&["A", "B"]))])
        ),
        Err(UserInputAnswerError::NotMultiple("s".into()))
    );
    assert_eq!(
        validate_user_input_answers(&qs, &answers(&[("m", ch(&["A", "B"]))])),
        Err(UserInputAnswerError::Missing("s".into()))
    );
    assert_eq!(
        validate_user_input_answers(
            &qs,
            &answers(&[("m", ch(&["A", "B"])), ("s", txt("C")), ("x", txt("?"))])
        ),
        Err(UserInputAnswerError::Unknown("x".into()))
    );
    // Texte libre accepté par défaut, refusé quand allowCustomAnswer = false.
    assert!(
        validate_user_input_answers(
            std::slice::from_ref(&single),
            &answers(&[("s", txt("Autre chose"))])
        )
        .is_ok()
    );
    let mut closed = single.clone();
    closed.allow_custom_answer = Some(false);
    assert!(
        validate_user_input_answers(&[closed], &answers(&[("s", txt("Autre chose"))])).is_err()
    );
    // Ne rien cocher répond "aucune" sauf si un choix est requis ; une question facultative peut manquer.
    let plain_multi = q("p", true);
    assert!(
        validate_user_input_answers(
            std::slice::from_ref(&plain_multi),
            &answers(&[("p", ch(&[]))])
        )
        .is_ok()
    );
    let mut required = plain_multi.clone();
    required.required = Some(true);
    assert!(validate_user_input_answers(&[required], &answers(&[("p", ch(&[]))])).is_err());
    let mut optional = single;
    optional.required = Some(false);
    assert!(validate_user_input_answers(&[optional], &BTreeMap::new()).is_ok());
}

#[test]
fn agent_text_lists_one_block_per_question_and_answers_roundtrip() {
    let qs = vec![q("m", true), q("s", false)];
    let a = answers(&[
        ("m", UserInputAnswer::Choices(vec![])),
        ("s", UserInputAnswer::Text("B".into())),
    ]);
    assert_eq!(
        format_user_input_answers(&qs, &a),
        "m?\nNone selected\n\ns?\nB"
    );
    let json = serde_json::to_value(&a).unwrap();
    assert_eq!(json, serde_json::json!({"m": [], "s": "B"}));
    assert_eq!(
        serde_json::from_value::<BTreeMap<String, UserInputAnswer>>(json).unwrap(),
        a
    );
    // Une ancienne demande à une question se relit sans `questions`.
    let old = r#"{"type":"user_input_request","request_id":"a","prompt":"p","options":["x"],"answer":null}"#;
    match serde_json::from_str::<TurnItemKind>(old).unwrap() {
        TurnItemKind::UserInputRequest {
            questions,
            answers,
            dismissible,
            ..
        } => {
            assert!(questions.is_empty() && answers.is_empty() && !dismissible)
        }
        other => panic!("{other:?}"),
    }
}
