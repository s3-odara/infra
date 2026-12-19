use serde::{Deserialize, Serialize};

pub const MEET_CONTROL_MAX_REQUEST_BYTES: usize = 512;
pub const MEET_CONTROL_MAX_RESPONSE_BYTES: usize = 2048;

#[derive(Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum MeetControlRequest {
    CreateCall { name: String },
    CloseCall { room_id: String },
}

#[derive(Debug, Deserialize, Serialize, PartialEq, Eq)]
pub struct CreatedCall {
    pub room_id: String,
    pub expires_at_secs: u64,
}

#[derive(Debug, Deserialize, Serialize, PartialEq, Eq)]
pub struct ClosedCall {
    pub room_name: String,
    pub livekit_deleted: bool,
}

#[derive(Debug, Deserialize, Serialize, PartialEq, Eq)]
pub struct MeetControlError;

pub type CreateCallResponse = std::result::Result<CreatedCall, MeetControlError>;
pub type CloseCallResponse = std::result::Result<Option<ClosedCall>, MeetControlError>;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NameError {
    Empty,
    Invalid,
}

pub fn is_valid_room_id(room_id: &str) -> bool {
    (16..=64).contains(&room_id.len())
        && room_id
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_')
}

fn validate_name(raw: &str, max_chars: usize) -> std::result::Result<&str, NameError> {
    let name = raw.trim();
    if name.is_empty() {
        return Err(NameError::Empty);
    }
    if name.chars().count() > max_chars || name.chars().any(char::is_control) {
        return Err(NameError::Invalid);
    }
    Ok(name)
}

pub fn validate_participant_name(raw: &str) -> std::result::Result<&str, NameError> {
    validate_name(raw, 64)
}

pub fn validate_call_name(raw: &str) -> std::result::Result<&str, NameError> {
    validate_name(raw, 100)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_room_ids_and_names() {
        assert!(is_valid_room_id("AbCdEfGhIjKlMnOpQrStUv"));
        assert!(!is_valid_room_id("short"));
        assert!(!is_valid_room_id("../etc/passwd123456"));
        assert_eq!(validate_participant_name("  Alice  "), Ok("Alice"));
        assert_eq!(validate_participant_name("   "), Err(NameError::Empty));
        assert_eq!(
            validate_participant_name("bad\nname"),
            Err(NameError::Invalid)
        );
        assert_eq!(validate_call_name("  Weekly call  "), Ok("Weekly call"));
        assert_eq!(validate_call_name("   "), Err(NameError::Empty));
        assert_eq!(validate_call_name("bad\nname"), Err(NameError::Invalid));
    }

    #[test]
    fn roundtrips_meet_control_messages() {
        let req = MeetControlRequest::CreateCall {
            name: "Weekly".to_owned(),
        };
        let encoded = serde_json::to_string(&req).unwrap();
        assert_eq!(
            serde_json::from_str::<MeetControlRequest>(&encoded).unwrap(),
            req
        );

        let created: CreateCallResponse = Ok(CreatedCall {
            room_id: "AbCdEfGhIjKlMnOpQrStUv".to_owned(),
            expires_at_secs: 1_700_000_000,
        });
        let encoded = serde_json::to_string(&created).unwrap();
        assert_eq!(
            serde_json::from_str::<CreateCallResponse>(&encoded).unwrap(),
            created
        );

        let closed: CloseCallResponse = Ok(Some(ClosedCall {
            room_name: "Weekly".to_owned(),
            livekit_deleted: true,
        }));
        let encoded = serde_json::to_string(&closed).unwrap();
        assert_eq!(
            serde_json::from_str::<CloseCallResponse>(&encoded).unwrap(),
            closed
        );

        let err_json = serde_json::to_string(&Err::<(), _>(MeetControlError)).unwrap();
        assert_eq!(
            serde_json::from_str::<CreateCallResponse>(&err_json).unwrap(),
            Err(MeetControlError)
        );
        assert_eq!(
            serde_json::from_str::<CloseCallResponse>(&err_json).unwrap(),
            Err(MeetControlError)
        );
    }
}
