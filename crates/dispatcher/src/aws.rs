//! The host's only external credential path.
//!
//! The host holds no GitHub token. `aws_signing_helper` signs with a TPM-resident
//! key through IAM Roles Anywhere and returns one-hour STS credentials. Those
//! credentials can receive from one SQS queue and call one Lambda function URL
//! (the broker), which validates every request against GitHub.

use gh_runner_core::{parse_event, protocol, Broker, JobEvent};
use hmac::{Hmac, Mac};
use serde::de::DeserializeOwned;
use serde::Deserialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::process::Command;
use std::sync::Mutex;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "PascalCase")]
pub struct Credentials {
    pub access_key_id: String,
    pub secret_access_key: String,
    #[serde(default)]
    pub session_token: Option<String>,
    #[serde(default)]
    pub expiration: Option<String>,
}

#[derive(Debug)]
pub enum Error {
    /// The broker or SQS answered with an HTTP status.
    Status(u16, String),
    Other(String),
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Error::Status(code, body) => write!(f, "{code}: {body}"),
            Error::Other(message) => f.write_str(message),
        }
    }
}

pub type Result<T> = std::result::Result<T, Error>;

pub fn now_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// Days since 1970-01-01 for a proleptic Gregorian date (H. Hinnant's algorithm).
fn days_from_civil(y: i64, m: i64, d: i64) -> i64 {
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let doy = (153 * (m + if m > 2 { -3 } else { 9 }) + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

fn civil_from_days(z: i64) -> (i64, i64, i64) {
    let z = z + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    (yoe + era * 400 + i64::from(m <= 2), m, d)
}

/// Parses `YYYY-MM-DDTHH:MM:SS[.fff]Z`.
pub fn parse_rfc3339(text: &str) -> Option<u64> {
    let b = text.as_bytes();
    if b.len() < 20
        || b[4] != b'-'
        || b[7] != b'-'
        || b[10] != b'T'
        || b[13] != b':'
        || b[16] != b':'
    {
        return None;
    }
    let n = |r: std::ops::Range<usize>| text.get(r)?.parse::<i64>().ok();
    let days = days_from_civil(n(0..4)?, n(5..7)?, n(8..10)?);
    let secs = days * 86_400 + n(11..13)? * 3600 + n(14..16)? * 60 + n(17..19)?;
    if !text.ends_with('Z') {
        return None;
    }
    u64::try_from(secs).ok()
}

/// `YYYYMMDDTHHMMSSZ` for SigV4.
pub fn amz_date(secs: u64) -> String {
    let days = (secs / 86_400) as i64;
    let rem = secs % 86_400;
    let (y, m, d) = civil_from_days(days);
    format!(
        "{y:04}{m:02}{d:02}T{:02}{:02}{:02}Z",
        rem / 3600,
        rem / 60 % 60,
        rem % 60
    )
}

type HmacSha256 = Hmac<Sha256>;

fn hmac(key: &[u8], data: &str) -> Vec<u8> {
    let mut mac = HmacSha256::new_from_slice(key).expect("HMAC accepts any key length");
    mac.update(data.as_bytes());
    mac.finalize().into_bytes().to_vec()
}

/// One SigV4 signature. `headers` are lowercase names; the result is the
/// `authorization` header value.
#[allow(clippy::too_many_arguments)]
pub fn sigv4(
    method: &str,
    path: &str,
    query: &str,
    headers: &[(String, String)],
    payload_hash: &str,
    creds: &Credentials,
    region: &str,
    service: &str,
    amz: &str,
) -> String {
    let mut sorted: Vec<&(String, String)> = headers.iter().collect();
    sorted.sort_by(|a, b| a.0.cmp(&b.0));
    let canonical_headers: String = sorted
        .iter()
        .map(|(k, v)| format!("{k}:{}\n", v.trim()))
        .collect();
    let signed: Vec<&str> = sorted.iter().map(|(k, _)| k.as_str()).collect();
    let signed = signed.join(";");
    let canonical =
        format!("{method}\n{path}\n{query}\n{canonical_headers}\n{signed}\n{payload_hash}");
    let day = &amz[..8];
    let scope = format!("{day}/{region}/{service}/aws4_request");
    let to_sign = format!(
        "AWS4-HMAC-SHA256\n{amz}\n{scope}\n{}",
        hex::encode(Sha256::digest(canonical.as_bytes()))
    );
    let mut key = format!("AWS4{}", creds.secret_access_key).into_bytes();
    for part in [day, region, service, "aws4_request"] {
        key = hmac(&key, part);
    }
    let signature = hex::encode(hmac(&key, &to_sign));
    format!(
        "AWS4-HMAC-SHA256 Credential={}/{scope}, SignedHeaders={signed}, Signature={signature}",
        creds.access_key_id
    )
}

/// SQS's `ReceiveMessage` reply.
#[derive(Deserialize)]
struct Reply {
    #[serde(rename = "Messages", default)]
    messages: Vec<Message>,
}

#[derive(Deserialize)]
struct Message {
    #[serde(rename = "ReceiptHandle")]
    receipt_handle: String,
    #[serde(rename = "Body")]
    body: String,
}

/// The messages of one receive.
#[derive(Debug, Default)]
pub struct Batch {
    pub events: Vec<JobEvent>,
    /// `DeleteMessageBatch` entries of every message, usable or not: a message that cannot be
    /// used now cannot be used after a redelivery either.
    pub entries: Vec<Value>,
    /// How many messages held no usable event.
    pub dropped: usize,
}

impl From<Reply> for Batch {
    fn from(reply: Reply) -> Self {
        let mut batch = Batch::default();
        for (index, message) in reply.messages.into_iter().enumerate() {
            batch
                .entries
                .push(json!({"Id": index.to_string(), "ReceiptHandle": message.receipt_handle}));
            match parse_event(&message.body) {
                Some(event) => batch.events.push(event),
                None => batch.dropped += 1,
            }
        }
        batch
    }
}

pub struct Aws {
    broker: Broker,
    agent: ureq::Agent,
    cache: Mutex<Option<(Credentials, u64)>>,
}

impl Aws {
    pub fn new(broker: Broker) -> Self {
        let agent = ureq::AgentBuilder::new()
            .timeout(Duration::from_secs(90))
            .build();
        Aws {
            broker,
            agent,
            cache: Mutex::new(None),
        }
    }

    /// STS credentials from the TPM key, refreshed five minutes before they expire.
    fn credentials(&self) -> Result<Credentials> {
        let mut cache = self
            .cache
            .lock()
            .map_err(|_| Error::Other("credential cache poisoned".into()))?;
        let now = now_secs();
        if let Some((creds, expires)) = cache.as_ref() {
            if now + 300 < *expires {
                return Ok(creds.clone());
            }
        }
        let b = &self.broker;
        let out = Command::new(&b.signing_helper)
            .args([
                "credential-process",
                "--certificate",
                &b.certificate,
                "--private-key",
                &b.private_key,
            ])
            .args([
                "--trust-anchor-arn",
                &b.trust_anchor_arn,
                "--profile-arn",
                &b.profile_arn,
            ])
            .args(["--role-arn", &b.role_arn, "--region", &b.region])
            .output()
            .map_err(|e| Error::Other(format!("{}: {e}", b.signing_helper)))?;
        if !out.status.success() {
            let stderr = String::from_utf8_lossy(&out.stderr);
            return Err(Error::Other(format!(
                "signing helper failed: {}",
                stderr.chars().take(300).collect::<String>()
            )));
        }
        let creds: Credentials = serde_json::from_slice(&out.stdout)
            .map_err(|e| Error::Other(format!("signing helper output: {e}")))?;
        let expires = creds
            .expiration
            .as_deref()
            .and_then(parse_rfc3339)
            .unwrap_or(now + 900);
        *cache = Some((creds.clone(), expires));
        Ok(creds)
    }

    fn post<T: DeserializeOwned>(
        &self,
        url: &str,
        service: &str,
        body: &Value,
        extra: &[(&str, &str)],
    ) -> Result<T> {
        let creds = self.credentials()?;
        let rest = url
            .strip_prefix("https://")
            .ok_or_else(|| Error::Other(format!("not https: {url}")))?;
        let (host, path) = match rest.find('/') {
            Some(i) => (&rest[..i], &rest[i..]),
            None => (rest, "/"),
        };
        let payload = serde_json::to_vec(body).map_err(|e| Error::Other(e.to_string()))?;
        let payload_hash = hex::encode(Sha256::digest(&payload));
        let amz = amz_date(now_secs());
        let mut headers: Vec<(String, String)> = vec![
            ("host".into(), host.into()),
            ("x-amz-date".into(), amz.clone()),
            ("x-amz-content-sha256".into(), payload_hash.clone()),
        ];
        if let Some(token) = &creds.session_token {
            headers.push(("x-amz-security-token".into(), token.clone()));
        }
        headers.extend(extra.iter().map(|(k, v)| (k.to_string(), v.to_string())));
        let authorization = sigv4(
            "POST",
            path,
            "",
            &headers,
            &payload_hash,
            &creds,
            &self.broker.region,
            service,
            &amz,
        );
        let mut request = self.agent.post(url).set("authorization", &authorization);
        for (k, v) in headers.iter().filter(|(k, _)| k != "host") {
            request = request.set(k, v);
        }
        match request.send_bytes(&payload) {
            Ok(response) => response
                .into_json::<T>()
                .map_err(|e| Error::Other(format!("{service} reply: {e}"))),
            Err(ureq::Error::Status(code, response)) => {
                let body = response.into_string().unwrap_or_default();
                Err(Error::Status(code, body.chars().take(300).collect()))
            }
            Err(e) => Err(Error::Other(format!("{service}: {e}"))),
        }
    }

    fn sqs<T: DeserializeOwned>(&self, action: &str, mut body: Value) -> Result<T> {
        body["QueueUrl"] = json!(self.broker.queue_url);
        let url = format!("https://sqs.{}.amazonaws.com/", self.broker.region);
        let target = format!("AmazonSQS.{action}");
        self.post(
            &url,
            "sqs",
            &body,
            &[
                ("content-type", "application/x-amz-json-1.0"),
                ("x-amz-target", &target),
            ],
        )
    }

    /// Messages are deleted only after the dispatcher saved its state (`State::commit`).
    pub fn receive(&self, wait: u32) -> Result<Batch> {
        let reply: Reply = self.sqs(
            "ReceiveMessage",
            json!({"MaxNumberOfMessages": 10, "WaitTimeSeconds": wait}),
        )?;
        Ok(reply.into())
    }

    /// Entries that could not be deleted come back after the visibility timeout.
    pub fn acknowledge(&self, entries: Vec<Value>) -> Result<usize> {
        if entries.is_empty() {
            return Ok(0);
        }
        let reply: Value = self.sqs("DeleteMessageBatch", json!({"Entries": entries}))?;
        Ok(reply
            .get("Failed")
            .and_then(Value::as_array)
            .map_or(0, Vec::len))
    }

    pub fn call<T: DeserializeOwned>(&self, request: &protocol::Request<'_>) -> Result<T> {
        let body = serde_json::to_value(request).map_err(|e| Error::Other(e.to_string()))?;
        let url = self.broker.url.clone();
        self.post(
            &url,
            "lambda",
            &body,
            &[("content-type", "application/json")],
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dates_round_trip() {
        let t = parse_rfc3339("2015-08-30T12:36:00Z").unwrap();
        assert_eq!(amz_date(t), "20150830T123600Z");
        assert_eq!(
            parse_rfc3339("2026-12-13T00:00:00.123Z"),
            parse_rfc3339("2026-12-13T00:00:00Z")
        );
        assert_eq!(parse_rfc3339("garbage"), None);
    }

    #[test]
    fn a_bad_message_neither_hides_the_others_nor_comes_back() {
        let good = |id: u64| {
            json!({"detail": {"action": "queued",
                "workflow_job": {"id": id, "labels": ["self-2vcpu-ubuntu-2404"]},
                "repository": {"full_name": "acme/app", "owner": {"login": "acme"}}}})
            .to_string()
        };
        let no_repository =
            json!({"detail": {"action": "queued", "workflow_job": {"id": 3, "labels": ["x"]}}});
        let bodies = [
            good(1),
            "not json".to_string(),
            no_repository.to_string(),
            good(2),
        ];
        let messages: Vec<Value> = bodies
            .iter()
            .enumerate()
            .map(|(i, body)| json!({"ReceiptHandle": format!("r{i}"), "Body": body}))
            .collect();
        let reply: Reply = serde_json::from_value(json!({ "Messages": messages })).unwrap();
        let batch = Batch::from(reply);
        let ids: Vec<u64> = batch.events.iter().map(|e| e.job_id).collect();
        assert_eq!(ids, [1, 2]);
        assert_eq!(batch.dropped, 2);
        assert_eq!(
            batch.entries,
            (0..4)
                .map(|i| json!({"Id": i.to_string(), "ReceiptHandle": format!("r{i}")}))
                .collect::<Vec<_>>()
        );
        // An empty queue answers without `Messages`.
        let empty = Batch::from(serde_json::from_value::<Reply>(json!({})).unwrap());
        assert!(empty.events.is_empty() && empty.entries.is_empty() && empty.dropped == 0);
    }

    /// The worked example of the AWS Signature Version 4 documentation (IAM ListUsers).
    #[test]
    fn matches_the_aws_example() {
        let creds = Credentials {
            access_key_id: "AKIDEXAMPLE".into(),
            secret_access_key: "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY".into(),
            session_token: None,
            expiration: None,
        };
        let headers = vec![
            (
                "content-type".to_string(),
                "application/x-www-form-urlencoded; charset=utf-8".to_string(),
            ),
            ("host".to_string(), "iam.amazonaws.com".to_string()),
            ("x-amz-date".to_string(), "20150830T123600Z".to_string()),
        ];
        let empty = hex::encode(Sha256::digest(b""));
        let auth = sigv4(
            "GET",
            "/",
            "Action=ListUsers&Version=2010-05-08",
            &headers,
            &empty,
            &creds,
            "us-east-1",
            "iam",
            "20150830T123600Z",
        );
        assert!(
            auth.ends_with(
                "Signature=5d672d79c15b13162d9279b0855cfba6789a8edb4c82c400e06b5924a6f2b5d7"
            ),
            "{auth}"
        );
        assert!(auth.contains("SignedHeaders=content-type;host;x-amz-date"));
    }
}
