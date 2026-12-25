use super::*;
use serde_json::{json, Value};

const PASSWORD: &[u8] = b"synthetic-only-password";

fn text_turn(id: &str) -> Value {
    json!({"id": id, "user": "synthetic user", "assistant": "synthetic reply", "at": 1000, "epoch": 1})
}

fn document() -> Value {
    json!({
        "schema": 1,
        "epoch": 1,
        "mind": {"schema":1, "scope":SCOPE, "feedback":[]},
        "agenda": {"schema":1, "scope":null, "shownDate":null, "shownFingerprint":null,
                   "dismissedDate":null, "dismissedFingerprint":null},
        "turns": [text_turn("synthetic-turn")],
    })
}

fn bytes(value: &Value) -> Vec<u8> {
    serde_json::to_vec(value).unwrap()
}

fn unpack(data: &[u8]) -> Value {
    serde_json::from_slice(data).unwrap()
}

fn rejected(value: &Value) {
    assert!(preview(&bytes(value)).is_err());
    // Invalid content must fail before the password KDF or encryption.
    assert!(seal(&bytes(value), PASSWORD).is_err());
}

fn wav() -> Vec<u8> {
    // A canonical recording of synthetic silence; never user data.
    let mut out = Vec::new();
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&(44u32 + 9600 - 8).to_le_bytes());
    out.extend_from_slice(b"WAVEfmt ");
    out.extend_from_slice(&16u32.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&16_000u32.to_le_bytes());
    out.extend_from_slice(&32_000u32.to_le_bytes());
    out.extend_from_slice(&2u16.to_le_bytes());
    out.extend_from_slice(&16u16.to_le_bytes());
    out.extend_from_slice(b"data");
    out.extend_from_slice(&9600u32.to_le_bytes());
    out.resize(44 + 9600, 0);
    out
}

fn pixel() -> Vec<u8> {
    // Existing PNG crate creates a deterministic synthetic one-pixel RGBA.
    let mut out = Vec::new();
    {
        let mut encoder = png::Encoder::new(&mut out, 1, 1);
        encoder.set_color(png::ColorType::Rgba);
        encoder.set_depth(png::BitDepth::Eight);
        let mut writer = encoder.write_header().unwrap();
        writer.write_image_data(&[3, 4, 5, 255]).unwrap();
        writer.finish().unwrap();
    }
    out
}

fn media_document() -> Value {
    let mut archive = document();
    archive["schema"] = json!(2);
    archive["turns"] = json!([
        text_turn("synthetic-turn"),
        {"id":"synthetic-sticker", "user":"[表情包]", "assistant":"", "at":1001, "epoch":0,
         "userSticker":{"id":"synthetic-pixel", "png":STANDARD.encode(pixel())}},
        {"id":"synthetic-voice", "user":"synthetic transcript", "assistant":"synthetic reply", "at":1002, "epoch":1,
         "userVoice":{"wav":STANDARD.encode(wav())}},
    ]);
    archive
}

#[test]
fn typed_roundtrip_preserves_history_and_mind_but_resets_agenda() {
    let mut archive = media_document();
    archive["mind"]["feedback"] = json!([{
        "id":"feedback:synthetic-turn", "sourceTurnId":"synthetic-turn",
        "topic":"synthetic topic", "text":"本人表示该做法有帮助：谢谢", "at":2000,
    }]);
    archive["agenda"] = json!({"schema":1, "scope":SCOPE, "shownDate":"2024-02-29",
        "shownFingerprint":"synthetic-fingerprint", "dismissedDate":"2024-03-01", "dismissedFingerprint":null});
    let sealed = seal(&bytes(&archive), PASSWORD).unwrap();
    assert!(sealed.starts_with(MAGIC));
    let opened = open(&sealed, PASSWORD).unwrap();
    assert_eq!(preview(&opened).unwrap(), [2, 3, 1, 1]);
    archive["agenda"] = json!({"schema":1, "scope":SCOPE});
    assert_eq!(unpack(&opened), archive);
}

#[test]
fn old_schema_without_agenda_and_valid_empty_history() {
    let mut archive = document();
    archive.as_object_mut().unwrap().remove("agenda");
    let sealed = seal(&bytes(&archive), PASSWORD).unwrap();
    let opened = open(&sealed, PASSWORD).unwrap();
    assert_eq!(preview(&opened).unwrap(), [1, 1, 0, 0]);
    archive["agenda"] = json!({"schema":1, "scope":SCOPE});
    assert_eq!(unpack(&opened), archive);

    archive["epoch"] = json!(0);
    archive["turns"] = json!([]);
    assert_eq!(preview(&bytes(&archive)).unwrap(), [1, 0, 0, 0]);
    let normalized = portable_json(&bytes(&archive)).unwrap();
    assert_eq!(unpack(&normalized), archive);
    assert!(preview(b"").is_err());
}

#[test]
fn sealed_envelope_random_and_authentication_failure() {
    let plain = bytes(&document());
    let good = seal(&plain, PASSWORD).unwrap();
    let another = seal(&plain, PASSWORD).unwrap();
    assert_ne!(&good[8..24], &another[8..24]);
    assert_ne!(&good[24..36], &another[24..36]);
    assert_ne!(&good[36..], &another[36..]);
    assert_eq!(good.len(), portable_json(&plain).unwrap().len() + HEADER_LEN + TAG_LEN);
    assert!(!good.windows(b"synthetic user".len()).any(|w| w == b"synthetic user"));
    let opened = open(&good, PASSWORD).unwrap();
    assert_eq!(preview(&opened).unwrap(), [1, 1, 0, 0]);
    assert!(open(&good, b"wrong-password").is_err());
    for pos in [0, 8, 24, HEADER_LEN, good.len() - 1] {
        let mut bad = good.clone();
        bad[pos] ^= 1;
        assert!(open(&bad, PASSWORD).is_err());
    }
    for len in [0, MAGIC.len(), HEADER_LEN, HEADER_LEN + TAG_LEN, good.len() - 1] {
        assert!(open(&good[..len], PASSWORD).is_err());
    }
    let mut trailing = good;
    trailing.push(0);
    assert!(open(&trailing, PASSWORD).is_err());
}

#[test]
fn authenticated_but_nonportable_json_still_refused() {
    // Simulate a different producer encrypting an unsupported document. This
    // fixture uses the existing ring API only, and synthetic credentials.
    let mut archive = document();
    archive["recall"] = json!(true);
    let mut data = bytes(&archive);
    let mut header = [0u8; HEADER_LEN];
    header[..8].copy_from_slice(MAGIC);
    SystemRandom::new().fill(&mut header[8..]).unwrap();
    let key = key(PASSWORD, &header[8..24]).unwrap();
    let nonce = aead::Nonce::try_assume_unique_for_key(&header[24..]).unwrap();
    key.seal_in_place_append_tag(nonce, aead::Aad::from(&header), &mut data).unwrap();
    let mut sealed = header.to_vec();
    sealed.extend_from_slice(&data);
    assert!(open(&sealed, PASSWORD).is_err());
}

#[test]
fn strict_typed_shape_and_no_configuration_or_authorization() {
    for key in ["config", "provider", "endpoint", "model", "apiKey", "revision", "history", "recall", "initiative", "privacy", "temporary", "metadata"] {
        let mut archive = document();
        archive[key] = json!(true);
        rejected(&archive);
    }
    for key in ["consent", "temporary", "scope", "token", "metadata"] {
        let mut archive = document();
        archive["turns"][0][key] = json!(false);
        rejected(&archive);
    }
    let mut bad = document();
    bad["agenda"]["initiative"] = json!(true);
    rejected(&bad);
    bad = document();
    bad["mind"]["permissions"] = json!({});
    rejected(&bad);
    bad = document();
    bad["agenda"] = Value::Null;
    rejected(&bad);
    bad = document();
    bad["mind"] = json!([1, SCOPE, []]);
    rejected(&bad);
    bad = document();
    bad["turns"] = json!([["row", "user", "assistant", 1, 1]]);
    rejected(&bad);
    rejected(&json!([1, 1, {"schema":1,"scope":SCOPE,"feedback":[]}, null, []]));

    let raw = bytes(&document());
    let mut duplicate = b"{\"schema\":1,".to_vec();
    duplicate.extend_from_slice(&raw[1..]);
    assert!(preview(&duplicate).is_err());
    let mut tail = raw;
    tail.extend_from_slice(b"{}\n");
    assert!(preview(&tail).is_err());
    assert!(preview(b"\xff").is_err());
}

#[test]
fn value_and_feedback_cross_checks() {
    for (field, invalid) in [("schema", json!(3)), ("schema", json!(1.0)), ("epoch", json!(-1)), ("epoch", json!(MAX_EPOCH + 1))] {
        let mut archive = document();
        archive[field] = invalid;
        rejected(&archive);
    }
    for (field, invalid) in [
        ("id", json!("")), ("user", json!("\u{feff}  ")), ("assistant", json!(" ")),
        ("epoch", json!(2)), ("at", json!(-1)), ("at", json!(MAX_AT_MS + 1)), ("at", json!(1.0)),
        ("at", json!("1000")), ("userVoice", Value::Null),
    ] {
        let mut archive = document();
        archive["turns"][0][field] = invalid;
        rejected(&archive);
    }
    let mut bad = document();
    bad["turns"] = json!([text_turn("same"), text_turn("same")]);
    rejected(&bad);
    bad = document();
    bad["mind"]["scope"] = json!("other-scope");
    rejected(&bad);
    bad = document();
    bad["agenda"]["scope"] = json!("other-scope");
    rejected(&bad);
    bad = document();
    bad["agenda"]["shownDate"] = json!("2025-02-29");
    rejected(&bad);

    let mut good = media_document();
    let row = json!({"id":"feedback:synthetic-turn", "sourceTurnId":"synthetic-turn", "text":"本人表示该做法有帮助：谢谢", "topic":"synthetic topic", "at":2000});
    good["mind"]["feedback"] = json!([row.clone()]);
    assert_eq!(preview(&bytes(&good)).unwrap(), [2, 3, 1, 1]);
    for (field, invalid) in [
        ("id", json!("other")), ("text", json!("not typed feedback")), ("topic", json!("")),
        ("at", json!(MAX_AT_MS + 1)), ("config", json!({})),
    ] {
        bad = good.clone();
        bad["mind"]["feedback"][0][field] = invalid;
        rejected(&bad);
    }
    for source in ["not-present", "synthetic-sticker", "synthetic-voice"] {
        bad = good.clone();
        bad["mind"]["feedback"][0]["sourceTurnId"] = json!(source);
        bad["mind"]["feedback"][0]["id"] = json!(format!("feedback:{source}"));
        rejected(&bad);
    }
    bad = good.clone();
    bad["turns"][0]["epoch"] = json!(0);
    rejected(&bad);
    good["mind"]["feedback"] = json!([row.clone(), row]);
    rejected(&good);
}

#[test]
fn media_shapes_and_limits() {
    let good = media_document();
    assert_eq!(preview(&bytes(&good)).unwrap(), [2, 3, 1, 1]);
    let mut bad = good.clone();
    bad["schema"] = json!(1);
    rejected(&bad);
    bad = good.clone();
    bad["turns"][1]["user"] = json!("foreign description");
    rejected(&bad);
    bad = good.clone();
    bad["turns"][1]["assistant"] = json!("not empty");
    rejected(&bad);
    bad = good.clone();
    bad["turns"][1]["userVoice"] = good["turns"][2]["userVoice"].clone();
    rejected(&bad);
    for (field, invalid) in [("id", json!("../synthetic")), ("png", json!("not base64")), ("path", json!("synthetic"))] {
        bad = good.clone();
        bad["turns"][1]["userSticker"][field] = invalid;
        rejected(&bad);
    }
    for invalid in [vec![0; MAX_PNG_BYTES + 1], {
        let mut png = pixel(); png.push(0); png
    }, {
        let mut png = pixel(); png[16..20].copy_from_slice(&193u32.to_be_bytes()); png
    }, {
        let mut png = pixel(); png.pop(); png
    }] {
        bad = good.clone();
        bad["turns"][1]["userSticker"]["png"] = json!(STANDARD.encode(invalid));
        rejected(&bad);
    }
    // PNG text/animation chunks are not portable sticker pixels; even a
    // correctly encrypted archive may not send opaque container metadata.
    let png = pixel();
    for kind in [b"tEXt", b"acTL", b"iCCP"] {
        let mut injected = png[..png.len() - 12].to_vec();
        injected.extend_from_slice(&[0; 4]);
        injected.extend_from_slice(kind);
        injected.extend_from_slice(&[0; 4]);
        injected.extend_from_slice(&png[png.len() - 12..]);
        bad = good.clone();
        bad["turns"][1]["userSticker"]["png"] = json!(STANDARD.encode(injected));
        rejected(&bad);
    }
    bad = good.clone();
    bad["turns"][2]["userVoice"]["path"] = json!("synthetic");
    rejected(&bad);
    for invalid in [vec![0; MAX_WAV_BYTES + 2], {
        let mut w = wav(); w.push(0); w
    }, {
        let mut w = wav(); w[24..28].copy_from_slice(&8000u32.to_le_bytes()); w
    }, {
        let mut w = wav(); w[40..44].copy_from_slice(&1u32.to_le_bytes()); w
    }, {
        let mut w = wav(); w.truncate(44 + 9598); w
    }] {
        bad = good.clone();
        bad["turns"][2]["userVoice"]["wav"] = json!(STANDARD.encode(invalid));
        rejected(&bad);
    }
    let encoded = STANDARD.encode(wav());
    bad = good.clone();
    bad["turns"][2]["userVoice"]["wav"] = json!(encoded.trim_end_matches('='));
    rejected(&bad);
}

#[test]
fn bounded_capacity_and_password_bytes() {
    let mut archive = document();
    archive["agenda"] = json!({"schema":1,"scope":SCOPE});
    archive["turns"] = json!([text_turn("a"), text_turn("b")]);
    archive["turns"][0]["assistant"] = json!("A".repeat(MAX_ASSISTANT_BYTES));
    archive["turns"][1]["assistant"] = json!("");
    let remaining = MAX_ARCHIVE_BYTES - bytes(&archive).len();
    archive["turns"][1]["assistant"] = json!("B".repeat(remaining));
    let exactly = bytes(&archive);
    assert_eq!(exactly.len(), MAX_ARCHIVE_BYTES);
    assert_eq!(portable_json(&exactly).unwrap().len(), MAX_ARCHIVE_BYTES);
    let sealed = seal(&exactly, PASSWORD).unwrap();
    assert_eq!(sealed.len(), MAX_SEALED_BYTES);
    assert_eq!(unpack(&open(&sealed, PASSWORD).unwrap()), archive);
    let mut oversized = exactly;
    oversized.push(b' ');
    assert!(preview(&oversized).is_err());
    assert!(seal(&oversized, PASSWORD).is_err());
    let mut oversized = sealed;
    oversized.push(0);
    assert!(open(&oversized, PASSWORD).is_err());

    archive = document();
    archive["turns"] = json!((0..MAX_ENTRIES).map(|i| text_turn(&i.to_string())).collect::<Vec<_>>());
    assert_eq!(preview(&bytes(&archive)).unwrap(), [1, MAX_ENTRIES as i32, 0, 0]);
    archive["turns"].as_array_mut().unwrap().push(text_turn("excess"));
    rejected(&archive);

    assert!(valid_password(b"1234567").is_err());
    assert!(valid_password("一二三四五六七".as_bytes()).is_err());
    assert!(valid_password("一二三四五六七八".as_bytes()).is_ok());
    assert!(valid_password(b"12345678").is_ok());
    assert!(valid_password(&[b'x'; MAX_PASSWORD_BYTES]).is_ok());
    assert!(valid_password(&[b'x'; MAX_PASSWORD_BYTES + 1]).is_err());
    assert!(valid_password(&[255; 8]).is_err());
    assert!(seal(&bytes(&document()), b"short").is_err());
}
