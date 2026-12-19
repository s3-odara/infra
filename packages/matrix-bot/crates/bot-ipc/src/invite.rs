use serde::{Deserialize, Serialize};

pub const INVITE_IPC_MAX_RESPONSE_BYTES: usize = 1024;

#[derive(Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum InviteResponse {
    Ok { token: String, expiry_ms: u64 },
    Error,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roundtrips_invite_ipc_response() {
        let res = InviteResponse::Ok {
            token: "abc".to_owned(),
            expiry_ms: 123_456,
        };
        let encoded = serde_json::to_string(&res).unwrap();
        assert_eq!(
            serde_json::from_str::<InviteResponse>(&encoded).unwrap(),
            res
        );
    }
}
