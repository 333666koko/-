//! Portable Pocket history only. No device key, provider configuration, consent,
//! filesystem or network access. The caller owns authorization, CAS and storage.
//!
//! PKTARC01: [magic:8][salt:16][nonce:12][AES-256-GCM ciphertext][tag:16].
//! The complete header is authenticated as AAD. PBKDF2-HMAC-SHA256 (600,000
//! iterations) derives one key for one archive; both salt and nonce are random.
//! There is no attacker-controlled KDF parameter, length field or compression.
//! This is intentionally not the normal Luna backup format.

use base64::{engine::general_purpose::STANDARD, Engine as _};
use ring::{
    aead, pbkdf2,
    rand::{SecureRandom, SystemRandom},
};
use serde::{de, Deserialize, Deserializer, Serialize, Serializer};
use std::{collections::HashMap, fmt, io::Cursor, marker::PhantomData, num::NonZeroU32};
use zeroize::Zeroizing;

const MAGIC: &[u8; 8] = b"PKTARC01";
const SALT_LEN: usize = 16;
const NONCE_LEN: usize = 12;
const HEADER_LEN: usize = MAGIC.len() + SALT_LEN + NONCE_LEN;
const TAG_LEN: usize = 16;
pub(crate) const MAX_ARCHIVE_BYTES: usize = 2 * 1024 * 1024;
pub(crate) const MAX_SEALED_BYTES: usize = MAX_ARCHIVE_BYTES + HEADER_LEN + TAG_LEN;
pub(crate) const MAX_PASSWORD_BYTES: usize = 1024;
const MIN_PASSWORD_CHARS: usize = 8;
const MAX_ENTRIES: usize = 4096;
const MAX_ID_BYTES: usize = 256;
const MAX_USER_BYTES: usize = 64 * 1024;
const MAX_ASSISTANT_BYTES: usize = 1024 * 1024;
const MAX_PNG_BYTES: usize = 64 * 1024;
const MAX_WAV_BYTES: usize = 512 * 1024;
const MAX_EDGE: u32 = 192;
// Dart DateTime range in milliseconds; also below the JSON safe integer limit.
const MAX_AT_MS: u64 = 8_640_000_000_000_000;
const MAX_EPOCH: u64 = 2_147_483_647;
const SCOPE: &str = "perlica-private-mobile-v1";

/// Deliberately indistinguishable errors: do not log inputs or parser errors.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) struct ArchiveError;

impl fmt::Display for ArchiveError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("invalid Pocket archive or password")
    }
}
impl std::error::Error for ArchiveError {}

type Result<T> = std::result::Result<T, ArchiveError>;

fn valid_password(password: &[u8]) -> Result<()> {
    // UTF-8 as supplied, no trim, normalization or hidden truncation. The
    // caller owns the original password bytes, and must clear them separately.
    if !(MIN_PASSWORD_CHARS..=MAX_PASSWORD_BYTES).contains(&password.len())
        || std::str::from_utf8(password)
            .map_err(|_| ArchiveError)?
            .chars()
            .count() < MIN_PASSWORD_CHARS
    {
        return Err(ArchiveError);
    }
    Ok(())
}

fn key(password: &[u8], salt: &[u8]) -> Result<aead::LessSafeKey> {
    let mut material = Zeroizing::new([0u8; 32]);
    pbkdf2::derive(
        pbkdf2::PBKDF2_HMAC_SHA256,
        NonZeroU32::new(600_000).unwrap(),
        salt,
        password,
        &mut *material,
    );
    let key = aead::UnboundKey::new(&aead::AES_256_GCM, &*material)
        .map_err(|_| ArchiveError)?;
    Ok(aead::LessSafeKey::new(key))
}

/// Seal a complete, typed UTF-8 Pocket JSON schema 1/2 document. The local
/// agenda guard is reset to schema/scope only. All other admitted values survive.
/// Password is 8+ Unicode scalar values and at most 1024 UTF-8 bytes.
pub(crate) fn seal(archive: &[u8], password: &[u8]) -> Result<Vec<u8>> {
    valid_password(password)?;
    let mut plaintext = portable_json(archive)?;
    let mut header = [0u8; HEADER_LEN];
    header[..MAGIC.len()].copy_from_slice(MAGIC);
    SystemRandom::new()
        .fill(&mut header[MAGIC.len()..])
        .map_err(|_| ArchiveError)?;
    let key = key(password, &header[MAGIC.len()..MAGIC.len() + SALT_LEN])?;
    let nonce = aead::Nonce::try_assume_unique_for_key(&header[MAGIC.len() + SALT_LEN..])
        .map_err(|_| ArchiveError)?;
    let tag = key
        .seal_in_place_separate_tag(nonce, aead::Aad::from(&header), &mut plaintext[..])
        .map_err(|_| ArchiveError)?;
    let mut sealed = Vec::with_capacity(HEADER_LEN + plaintext.len() + TAG_LEN);
    sealed.extend_from_slice(&header);
    sealed.extend_from_slice(&plaintext);
    sealed.extend_from_slice(tag.as_ref());
    Ok(sealed)
}

/// Authenticate before parsing. No partial document is returned even for
/// correctly encrypted but unsupported JSON. Output is owned, zeroizing UTF-8
/// (not a storage version, and not authorization to restore anything).
pub(crate) fn open(sealed: &[u8], password: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
    if !(HEADER_LEN + TAG_LEN + 1..=MAX_SEALED_BYTES).contains(&sealed.len())
        || !sealed.starts_with(MAGIC)
    {
        return Err(ArchiveError);
    }
    valid_password(password)?;
    let (header, body) = sealed.split_at(HEADER_LEN);
    let key = key(password, &header[MAGIC.len()..MAGIC.len() + SALT_LEN])?;
    let nonce = aead::Nonce::try_assume_unique_for_key(&header[MAGIC.len() + SALT_LEN..])
        .map_err(|_| ArchiveError)?;
    let mut decoded = Zeroizing::new(body.to_vec());
    let plain = key
        .open_in_place(nonce, aead::Aad::from(header), &mut decoded[..])
        .map_err(|_| ArchiveError)?;
    // Keep all decrypted bytes inside a zeroizing owner, including any spare
    // space from the authentication tag, and normalize the agenda on import too.
    portable_json(plain)
}

/// Typed preview [schema, turns, stickers, voices]; callers preview only a
/// locally owned document or the authenticated result of open().
pub(crate) fn preview(archive: &[u8]) -> Result<[i32; 4]> {
    let document = parse(archive)?;
    Ok([
        i32::from(document.schema),
        document.turns.0.len() as i32,
        document.turns.0.iter().filter(|t| t.sticker.is_some()).count() as i32,
        document.turns.0.iter().filter(|t| t.voice.is_some()).count() as i32,
    ])
}

// Own typed strings in zeroizing buffers: the authenticated input and output
// and decoded media are also guarded. Avoid an untyped JSON tree retaining
// duplicate values or unknown fields. Serde's internal parser scratch and the
// cryptographic library's internal key representation are library-owned.
struct Text(Zeroizing<String>);

impl Text {
    fn as_str(&self) -> &str {
        self.0.as_str()
    }
    fn from_static(value: &'static str) -> Self {
        Self(Zeroizing::new(value.to_owned()))
    }
}

impl<'de> Deserialize<'de> for Text {
    fn deserialize<D: Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
        String::deserialize(d).map(|s| Self(Zeroizing::new(s)))
    }
}
impl Serialize for Text {
    fn serialize<S: Serializer>(&self, s: S) -> std::result::Result<S::Ok, S::Error> {
        s.serialize_str(self.as_str())
    }
}

// Serde's derived struct visitors can accept positional JSON arrays. Pocket
// accepts only named object fields, including at every nested object boundary.
fn object<'de, D: Deserializer<'de>, T: Deserialize<'de>>(
    d: D,
) -> std::result::Result<T, D::Error> {
    struct ObjectVisitor<T>(PhantomData<T>);
    impl<'de, T: Deserialize<'de>> de::Visitor<'de> for ObjectVisitor<T> {
        type Value = T;

        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("Pocket object")
        }
        fn visit_map<A: de::MapAccess<'de>>(self, map: A) -> std::result::Result<T, A::Error> {
            T::deserialize(de::value::MapAccessDeserializer::new(map))
        }
    }
    d.deserialize_map(ObjectVisitor(PhantomData))
}

struct Object<T>(T);

impl<'de, T: Deserialize<'de>> Deserialize<'de> for Object<T> {
    fn deserialize<D: Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
        object(d).map(Object)
    }
}

#[derive(Serialize)]
#[serde(transparent)]
struct Entries<T>(Vec<T>);

impl<'de, T: Deserialize<'de>> Deserialize<'de> for Entries<T> {
    fn deserialize<D: Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
        struct Visitor<T>(PhantomData<T>);
        impl<'de, T: Deserialize<'de>> de::Visitor<'de> for Visitor<T> {
            type Value = Entries<T>;

            fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.write_str("bounded Pocket entries")
            }
            fn visit_seq<A: de::SeqAccess<'de>>(self, mut seq: A) -> std::result::Result<Self::Value, A::Error> {
                let mut rows = Vec::new();
                while rows.len() < MAX_ENTRIES {
                    match seq.next_element::<Object<T>>()? {
                        Some(row) => rows.push(row.0),
                        None => return Ok(Entries(rows)),
                    }
                }
                // No further typed elements or potentially large allocations.
                if seq.next_element::<de::IgnoredAny>()?.is_some() {
                    return Err(de::Error::custom("too many Pocket entries"));
                }
                Ok(Entries(rows))
            }
        }
        d.deserialize_seq(Visitor(PhantomData))
    }
}

// A missing field is allowed for old-format optional objects; explicit null
// is not a valid object in the controller's archive format.
fn present_object<'de, D: Deserializer<'de>, T: Deserialize<'de>>(
    d: D,
) -> std::result::Result<Option<T>, D::Error> {
    object(d).map(Some)
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Document {
    schema: u8,
    epoch: u64,
    #[serde(deserialize_with = "object")]
    mind: Mind,
    #[serde(default, deserialize_with = "present_object", skip_serializing_if = "Option::is_none")]
    agenda: Option<Agenda>,
    turns: Entries<Turn>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Mind {
    schema: u8,
    scope: Text,
    feedback: Entries<Feedback>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Feedback {
    id: Text,
    topic: Text,
    text: Text,
    source_turn_id: Text,
    at: u64,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Agenda {
    schema: u8,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    scope: Option<Text>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    shown_date: Option<Text>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    shown_fingerprint: Option<Text>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    dismissed_date: Option<Text>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    dismissed_fingerprint: Option<Text>,
}

impl Agenda {
    fn reset() -> Self {
        Self {
            schema: 1,
            scope: Some(Text::from_static(SCOPE)),
            shown_date: None,
            shown_fingerprint: None,
            dismissed_date: None,
            dismissed_fingerprint: None,
        }
    }

    fn validate(&self) -> Result<()> {
        if self.schema != 1 || self.scope.as_ref().is_some_and(|s| s.as_str() != SCOPE) {
            return Err(ArchiveError);
        }
        for date in [&self.shown_date, &self.dismissed_date].into_iter().flatten() {
            let value = date.as_str();
            if value.len() != 10 || !value.is_ascii()
                || !value.bytes().enumerate().all(|(i, byte)| {
                    if i == 4 || i == 7 { byte == b'-' } else { byte.is_ascii_digit() }
                })
                || chrono::NaiveDate::parse_from_str(value, "%Y-%m-%d").is_err()
            {
                return Err(ArchiveError);
            }
        }
        for fingerprint in [&self.shown_fingerprint, &self.dismissed_fingerprint].into_iter().flatten() {
            if fingerprint.as_str().encode_utf16().count() > 4000 {
                return Err(ArchiveError);
            }
        }
        Ok(())
    }
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Turn {
    id: Text,
    user: Text,
    assistant: Text,
    at: u64,
    epoch: u64,
    #[serde(rename = "userSticker", default, deserialize_with = "present_object", skip_serializing_if = "Option::is_none")]
    sticker: Option<Sticker>,
    #[serde(rename = "userVoice", default, deserialize_with = "present_object", skip_serializing_if = "Option::is_none")]
    voice: Option<Voice>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Sticker {
    id: Text,
    png: Text,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Voice {
    wav: Text,
}

fn blank(value: &str) -> bool {
    value.trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}').is_empty()
}

fn parse(archive: &[u8]) -> Result<Document> {
    if archive.is_empty() || archive.len() > MAX_ARCHIVE_BYTES {
        return Err(ArchiveError);
    }
    // Derived deny_unknown_fields rejects unknown fields at every object level
    // and duplicate known keys; integer types reject fractional or string values.
    let Object(document): Object<Document> = serde_json::from_slice(archive).map_err(|_| ArchiveError)?;
    if !matches!(document.schema, 1 | 2) || document.epoch > MAX_EPOCH
        || document.mind.schema != 1 || document.mind.scope.as_str() != SCOPE
    {
        return Err(ArchiveError);
    }
    if let Some(agenda) = &document.agenda {
        agenda.validate()?;
    }
    let mut ids = HashMap::with_capacity(document.turns.0.len());
    for turn in &document.turns.0 {
        let id = turn.id.as_str();
        let user = turn.user.as_str();
        let assistant = turn.assistant.as_str();
        let sticker = turn.sticker.is_some();
        let voice = turn.voice.is_some();
        if blank(id) || id.len() > MAX_ID_BYTES || blank(user) || user.len() > MAX_USER_BYTES
            || assistant.len() > MAX_ASSISTANT_BYTES || turn.at > MAX_AT_MS
            || turn.epoch > document.epoch || ((sticker || voice) && document.schema != 2)
            || (sticker && (voice || user != "[表情包]" || !assistant.is_empty()))
            || (!sticker && blank(assistant))
        {
            return Err(ArchiveError);
        }
        let feedback_source = !sticker && !voice && turn.epoch == document.epoch;
        if ids.insert(id, feedback_source).is_some() {
            return Err(ArchiveError);
        }
        if let Some(sticker) = &turn.sticker {
            validate_sticker(sticker)?;
        }
        if let Some(voice) = &turn.voice {
            validate_voice(voice)?;
        }
    }
    // Only a unique, current-epoch text source can carry feedback. No private
    // conversation content is classified or inspected for its semantic meaning.
    // Dart still rebuilds cognition from source turns and rechecks its own rules.
    for feedback in &document.mind.feedback.0 {
        let source = feedback.source_turn_id.as_str();
        let text = feedback.text.as_str();
        let body = text.strip_prefix("本人指出该做法/回复不合适：")
            .or_else(|| text.strip_prefix("本人表示该做法有帮助："))
            .ok_or(ArchiveError)?;
        if feedback.id.as_str().strip_prefix("feedback:") != Some(source)
            || ids.remove(source) != Some(true) || feedback.at > MAX_AT_MS
            || blank(feedback.topic.as_str()) || feedback.topic.as_str().len() > MAX_USER_BYTES
            || blank(body) || body.encode_utf16().count() > 120
        {
            return Err(ArchiveError);
        }
    }
    drop(ids);
    Ok(document)
}

fn portable_json(archive: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
    let mut document = parse(archive)?;
    document.agenda = Some(Agenda::reset());
    // Normalization also collapses insignificant whitespace and preserves all
    // typed strings/row ordering. At most a small constant can be added for an
    // older archive lacking agenda. No extra authorization fields are emitted.
    let mut json = Zeroizing::new(Vec::with_capacity(archive.len() + 128));
    serde_json::to_writer(&mut *json, &document).map_err(|_| ArchiveError)?;
    if json.len() > MAX_ARCHIVE_BYTES {
        return Err(ArchiveError);
    }
    Ok(json)
}

fn decode_media(encoded: &str, max: usize) -> Result<Zeroizing<Vec<u8>>> {
    // STANDARD enforces the standard alphabet, canonical padding and zero pad
    // bits; a legacy archive made by Dart base64Encode is already in this form.
    if encoded.is_empty() || encoded.len() % 4 != 0 || encoded.len() > ((max + 2) / 3) * 4 {
        return Err(ArchiveError);
    }
    let mut bytes = Zeroizing::new(vec![0; (encoded.len() / 4) * 3]);
    let size = STANDARD.decode_slice(encoded, &mut bytes[..]).map_err(|_| ArchiveError)?;
    if size > max {
        return Err(ArchiveError);
    }
    bytes.truncate(size);
    Ok(bytes)
}

fn validate_sticker(sticker: &Sticker) -> Result<()> {
    let id = sticker.id.as_str();
    if id.is_empty() || id.encode_utf16().count() > 128 || id.contains('/') || id.contains('\\') {
        return Err(ArchiveError);
    }
    let bytes = decode_media(sticker.png.as_str(), MAX_PNG_BYTES)?;
    // Only a bounded static PNG is admitted. Require exact chunk framing and
    // exclude arbitrary metadata, textual payloads, animation and trailing data.
    if !bytes.starts_with(b"\x89PNG\r\n\x1a\n") {
        return Err(ArchiveError);
    }
    let mut chunks = &bytes[8..];
    let mut first = true;
    loop {
        if chunks.len() < 12 {
            return Err(ArchiveError);
        }
        let data_len = u32::from_be_bytes(chunks[..4].try_into().map_err(|_| ArchiveError)?) as usize;
        let kind = &chunks[4..8];
        if data_len > chunks.len() - 12 || (first && kind != b"IHDR")
            || (!first && kind == b"IHDR")
        {
            return Err(ArchiveError);
        }
        first = false;
        if kind == b"IEND" {
            if data_len != 0 || chunks.len() != 12 {
                return Err(ArchiveError);
            }
            break;
        }
        if ![b"IHDR", b"PLTE", b"IDAT", b"tRNS", b"gAMA", b"cHRM", b"sRGB", b"sBIT", b"pHYs", b"bKGD"]
            .iter().any(|allowed| kind == allowed.as_slice())
        {
            return Err(ArchiveError);
        }
        chunks = &chunks[data_len + 12..];
    }
    // Use the existing bounded mature PNG decoder for image framing, CRC and
    // compressed data validation, not just a signature or claimed dimensions.
    let mut decoder = png::Decoder::new_with_limits(Cursor::new(&bytes[..]), png::Limits { bytes: 2 * 1024 * 1024 });
    decoder.set_transformations(png::Transformations::normalize_to_color8());
    decoder.set_ignore_text_chunk(true);
    decoder.set_ignore_iccp_chunk(true);
    let header = decoder.read_header_info().map_err(|_| ArchiveError)?;
    if !(1..=MAX_EDGE).contains(&header.width) || !(1..=MAX_EDGE).contains(&header.height) {
        return Err(ArchiveError);
    }
    let mut reader = decoder.read_info().map_err(|_| ArchiveError)?;
    let size = reader.output_buffer_size().ok_or(ArchiveError)?;
    if size > (MAX_EDGE * MAX_EDGE * 4) as usize {
        return Err(ArchiveError);
    }
    let mut pixels = Zeroizing::new(vec![0; size]);
    reader.next_frame(&mut pixels[..]).map_err(|_| ArchiveError)?;
    reader.finish().map_err(|_| ArchiveError)?;
    Ok(())
}

fn validate_voice(voice: &Voice) -> Result<()> {
    let wav = decode_media(voice.wav.as_str(), MAX_WAV_BYTES)?;
    // Exact Luna recorder layout: 44-byte RIFF/WAVE, PCM16LE mono at 16 kHz,
    // at least 0.3 s and no unknown chunks, contradictory sizes or extra bytes.
    if wav.len() < 44 + 9600 || (wav.len() - 44) % 2 != 0 {
        return Err(ArchiveError);
    }
    if &wav[..4] != b"RIFF" || wav[4..8] != ((wav.len() - 8) as u32).to_le_bytes()
        || &wav[8..16] != b"WAVEfmt " || wav[16..20] != 16u32.to_le_bytes()
        || wav[20..22] != 1u16.to_le_bytes() || wav[22..24] != 1u16.to_le_bytes()
        || wav[24..28] != 16_000u32.to_le_bytes() || wav[28..32] != 32_000u32.to_le_bytes()
        || wav[32..34] != 2u16.to_le_bytes() || wav[34..36] != 16u16.to_le_bytes()
        || &wav[36..40] != b"data" || wav[40..44] != ((wav.len() - 44) as u32).to_le_bytes()
    {
        return Err(ArchiveError);
    }
    Ok(())
}

#[cfg(test)]
mod tests;
