//! Narrow, explicitly initiated checks of MinIO SigV4 download links.
//! No link, credential, response body or remote error detail is returned or logged.
use serde::Serialize;
use std::collections::HashMap;
use std::fmt;
use std::time::{SystemTime, UNIX_EPOCH};
use url::Url;

const MAX_URL: usize = 16_000;
const MAX_EXPIRY: i64 = 7 * 24 * 60 * 60;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LinkInputError {
    InvalidUrl,
    EndpointMismatch,
    ObjectMismatch,
    InvalidSignatureFields,
    ClockUnavailable,
}

impl fmt::Display for LinkInputError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Self::InvalidUrl => "请输入完整且规范的 HTTP 或 HTTPS 下载链接。",
            Self::EndpointMismatch => "链接的协议、下载域名或端口与所选模板不匹配。",
            Self::ObjectMismatch => "链接不在所选模板的 Bucket、前缀或指定对象范围内。",
            Self::InvalidSignatureFields => "链接缺少有效的 S3 签名时间或其他必需签名字段。",
            Self::ClockUnavailable => "系统时间不可用，无法判断链接有效期。",
        })
    }
}

impl std::error::Error for LinkInputError {}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum TimeStatus {
    Unexpired,
    Expired,
    NotYetValid,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum ProbeStatus {
    NotRequested,
    SkippedOutsideTimeWindow,
    UnsupportedSignedHeaders,
    PartialContent,
    OkWithoutPartialContent,
    AccessDenied,
    NotFound,
    RangeNotSatisfiable,
    RedirectNotFollowed,
    RateLimited,
    ServerError,
    OtherHttp,
    Unavailable,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ProbeReport {
    pub status: ProbeStatus,
    pub http_status: Option<u16>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LinkCheck {
    pub time_status: TimeStatus,
    pub signed_at_unix: i64,
    pub expires_at_unix: i64,
    pub probe: ProbeReport,
}

// Deliberately no Debug impl: request_target still contains the signed query.
struct Prepared<'a> {
    secure: bool,
    host: String,
    port: u16,
    request_target: &'a str,
    signed_at: i64,
    expiry: i64,
    host_only: bool,
}

/// A synchronous network action only when probe is explicitly true. Invoke from
/// a worker, not the GUI thread. A known object can additionally pin its exact
/// decoded key; pasted links otherwise remain scoped to the saved bucket/prefix.
pub fn check(
    raw: &str,
    endpoint: &str,
    bucket: &str,
    prefix: &str,
    expected_key: Option<&str>,
    probe: bool,
) -> Result<LinkCheck, LinkInputError> {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| LinkInputError::ClockUnavailable)?
        .as_secs();
    let now = i64::try_from(now).map_err(|_| LinkInputError::ClockUnavailable)?;
    check_at(raw, endpoint, bucket, prefix, expected_key, probe, now, send_probe)
}

#[allow(clippy::too_many_arguments)]
fn check_at(
    raw: &str,
    endpoint: &str,
    bucket: &str,
    prefix: &str,
    expected_key: Option<&str>,
    probe: bool,
    now: i64,
    send: impl FnOnce(&Prepared<'_>) -> Option<(u16,bool)>,
) -> Result<LinkCheck, LinkInputError> {
    let prepared = prepare(raw, endpoint, bucket, prefix, expected_key)?;
    let time_status = if now >= prepared.expiry {
        TimeStatus::Expired
    } else if now < prepared.signed_at {
        TimeStatus::NotYetValid
    } else {
        TimeStatus::Unexpired
    };
    let no_probe = |status| ProbeReport {
        status,
        http_status: None,
    };
    let report = if !probe {
        no_probe(ProbeStatus::NotRequested)
    } else if time_status != TimeStatus::Unexpired {
        no_probe(ProbeStatus::SkippedOutsideTimeWindow)
    } else if !prepared.host_only {
        no_probe(ProbeStatus::UnsupportedSignedHeaders)
    } else {
        match send(&prepared) {
            Some((code,valid_range)) => ProbeReport {
                status: classify_http(code,valid_range),
                http_status: Some(code),
            },
            None => no_probe(ProbeStatus::Unavailable),
        }
    };
    Ok(LinkCheck {
        time_status,
        signed_at_unix: prepared.signed_at,
        expires_at_unix: prepared.expiry,
        probe: report,
    })
}

fn classify_http(code: u16, valid_range:bool) -> ProbeStatus {
    match code {
        206 if valid_range => ProbeStatus::PartialContent,
        200 => ProbeStatus::OkWithoutPartialContent,
        401 | 403 => ProbeStatus::AccessDenied,
        404 => ProbeStatus::NotFound,
        416 => ProbeStatus::RangeNotSatisfiable,
        300..=399 => ProbeStatus::RedirectNotFollowed,
        429 => ProbeStatus::RateLimited,
        500..=599 => ProbeStatus::ServerError,
        _ => ProbeStatus::OtherHttp,
    }
}

fn plain_http_url(s: &str) -> Option<(bool, &str, &str)> {
    if s.len() > MAX_URL
        || !s.bytes().all(|b| (0x21..=0x7e).contains(&b))
        || s.contains(['\\', '#'])
    {
        return None;
    }
    let (secure, tail) = if let Some(tail) = s.strip_prefix("https://") {
        (true, tail)
    } else {
        (false, s.strip_prefix("http://")?)
    };
    let boundary = tail.find(['/', '?']).unwrap_or(tail.len());
    let (authority, target) = tail.split_at(boundary);
    if authority.is_empty() || authority.contains(['@', '%']) {
        return None;
    }
    Some((secure, authority, target))
}

fn prepare<'a>(
    raw: &'a str,
    endpoint: &str,
    bucket: &str,
    prefix: &str,
    expected_key: Option<&str>,
) -> Result<Prepared<'a>, LinkInputError> {
    use LinkInputError::*;
    let (configured_secure, configured_authority, configured_target) = plain_http_url(endpoint).ok_or(EndpointMismatch)?;
    if !matches!(configured_target, "" | "/") {
        return Err(EndpointMismatch);
    }
    let configured = Url::parse(endpoint).map_err(|_| EndpointMismatch)?;
    let (secure, authority, request_target) = plain_http_url(raw).ok_or(InvalidUrl)?;
    // The template selects the protocol; never infer it from reachability or
    // rewrite a presigned target. Compare the written authority as well as the
    // parsed origin so extra/changed ports cannot be normalized into a match.
    if secure != configured_secure || !configured_authority.eq_ignore_ascii_case(authority) {
        return Err(EndpointMismatch);
    }
    let (raw_path, raw_query) = request_target.split_once('?').ok_or(InvalidSignatureFields)?;
    let standalone = Url::parse(raw).map_err(|_| InvalidUrl)?;
    let host = standalone.host_str().ok_or(InvalidUrl)?;
    let port = standalone.port_or_known_default().filter(|p| *p != 0).ok_or(InvalidUrl)?;
    if configured.host() != standalone.host()
        || configured.port_or_known_default() != Some(port)
        || !standalone.username().is_empty()
        || standalone.password().is_some()
    {
        return Err(EndpointMismatch);
    }

    // Validate raw path *before* trusting Url's path normalization. Never let
    // a dot segment, encoded separator, or nested escape move a request.
    let mut pieces = raw_path.strip_prefix('/').ok_or(ObjectMismatch)?.split('/');
    if bucket.is_empty() || pieces.next() != Some(bucket) {
        return Err(ObjectMismatch);
    }
    let key_parts = pieces
        .map(decode_segment)
        .collect::<Option<Vec<_>>>()
        .ok_or(ObjectMismatch)?;
    if key_parts.is_empty() {
        return Err(ObjectMismatch);
    }
    let key = key_parts.join("/");
    if standalone.path() != raw_path || standalone.query() != Some(raw_query) {
        return Err(InvalidUrl);
    }
    if (!prefix.is_empty()
        && !key
            .strip_prefix(prefix)
            .is_some_and(|remainder| remainder.starts_with('/') && remainder.len() > 1))
        || expected_key.is_some_and(|expected| expected != key)
    {
        return Err(ObjectMismatch);
    }

    let mut fields = HashMap::<String, (String, String)>::new();
    for field in raw_query.split('&') {
        let (raw_name, raw_value) = field.split_once('=').ok_or(InvalidSignatureFields)?;
        let name = decode(raw_name).ok_or(InvalidSignatureFields)?;
        let value = decode(raw_value).ok_or(InvalidSignatureFields)?;
        if name.is_empty()
            || !name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
            || value.chars().any(char::is_control)
            || fields.insert(name.to_ascii_lowercase(), (name, value)).is_some()
        {
            return Err(InvalidSignatureFields);
        }
    }
    let value = |key: &str| {
        fields
            .get(&key.to_ascii_lowercase())
            .filter(|(name, _)| name == key)
            .map(|(_, value)| value.as_str())
            .unwrap_or("")
    };
    let sig = value("X-Amz-Signature");
    let credential = value("X-Amz-Credential");
    let headers = value("X-Amz-SignedHeaders");
    if value("X-Amz-Algorithm") != "AWS4-HMAC-SHA256"
        || sig.len() != 64
        || !sig.as_bytes().iter().all(u8::is_ascii_hexdigit)
        || credential.is_empty()
        || !headers.split(';').any(|h| h == "host")
        || !headers
            .split(';')
            .all(|h| !h.is_empty() && h.bytes().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-'))
    {
        return Err(InvalidSignatureFields);
    }
    let signed_at = parse_utc(value("X-Amz-Date")).ok_or(InvalidSignatureFields)?;
    let seconds_str = value("X-Amz-Expires");
    if seconds_str.is_empty() || !seconds_str.bytes().all(|b| b.is_ascii_digit()) {
        return Err(InvalidSignatureFields);
    }
    let seconds = seconds_str
        .parse::<i64>()
        .ok()
        .filter(|n| (1..=MAX_EXPIRY).contains(n))
        .ok_or(InvalidSignatureFields)?;
    let expiry = signed_at.checked_add(seconds).ok_or(InvalidSignatureFields)?;
    Ok(Prepared {
        secure,
        host: host.to_owned(),
        port,
        request_target,
        signed_at,
        expiry,
        host_only: headers == "host",
    })
}

fn decode(raw: &str) -> Option<String> {
    let mut iter = raw.bytes();
    let mut decoded = Vec::with_capacity(raw.len());
    while let Some(b) = iter.next() {
        if b == b'%' {
            let hi = char::from(iter.next()?).to_digit(16)? as u8;
            let lo = char::from(iter.next()?).to_digit(16)? as u8;
            decoded.push((hi << 4) | lo);
        } else {
            // '+' is literal in SigV4 URI escaping; not an HTML form space.
            decoded.push(b);
        }
    }
    String::from_utf8(decoded).ok()
}

fn decode_segment(raw: &str) -> Option<String> {
    let text = decode(raw)?;
    if text.is_empty()
        || text.trim_end_matches(['.', ' ']).is_empty()
        || text.chars().any(|ch| ch.is_control() || matches!(ch, '/' | '\\' | ';'))
        // Permit real filenames such as "100%.txt", but reject a second layer
        // of percent encoding that a reverse proxy could interpret differently.
        || text
            .as_bytes()
            .windows(3)
            .any(|x| x[0] == b'%' && x[1].is_ascii_hexdigit() && x[2].is_ascii_hexdigit())
    {
        return None;
    }
    Some(text)
}

fn parse_utc(s: &str) -> Option<i64> {
    let b = s.as_bytes();
    if b.len() != 16 || b[8] != b'T' || b[15] != b'Z'
        || !b[..8].iter().chain(&b[9..15]).all(u8::is_ascii_digit)
    {
        return None;
    }
    let digits = |start: usize, end: usize| -> i64 {
        b[start..end]
            .iter()
            .fold(0, |value, digit| value * 10 + i64::from(*digit - b'0'))
    };
    let year = digits(0, 4);
    let month = digits(4, 6);
    let day = digits(6, 8);
    let hour = digits(9, 11);
    let minute = digits(11, 13);
    let second = digits(13, 15);
    if year < 1970 || !(1..=12).contains(&month) || hour > 23 || minute > 59 || second > 59 {
        return None;
    }
    let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
    let lengths = [31, if leap { 29 } else { 28 }, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
    let month = (month - 1) as usize;
    if !(1..=lengths[month]).contains(&day) {
        return None;
    }
    let leap_through = |y: i64| y / 4 - y / 100 + y / 400;
    let days = (year - 1970) * 365 + leap_through(year - 1) - leap_through(1969)
        + lengths[..month].iter().sum::<i64>() + day - 1;
    Some(days * 86_400 + hour * 3_600 + minute * 60 + second)
}

fn exact_first_byte_range(value:&str)->bool {
    let Some((unit, rest))=value.trim().split_once(' ') else{return false;};
    if !unit.eq_ignore_ascii_case("bytes"){return false;}
    let Some((range,total))=rest.split_once('/') else{return false;};
    range=="0-0"&&!total.is_empty()&&total.bytes().all(|b|b.is_ascii_digit())&&total.parse::<u64>().is_ok_and(|v|v>0)
}

#[cfg(windows)]
fn send_probe(p: &Prepared<'_>) -> Option<(u16,bool)> {
    use std::ffi::c_void;
    use std::ptr::{null, null_mut};
    use windows_sys::Win32::Networking::WinHttp::*;
    struct Handle(*mut c_void);
    impl Handle {
        fn new(raw: *mut c_void) -> Option<Self> {
            (!raw.is_null()).then(|| Self(raw))
        }
    }
    impl Drop for Handle {
        fn drop(&mut self) {
            unsafe { WinHttpCloseHandle(self.0) };
        }
    }
    fn wide(value: &str) -> Vec<u16> {
        value.encode_utf16().chain(Some(0)).collect()
    }
    fn option(request: &Handle, id: u32, value: u32) -> bool {
        // WinHTTP copies this DWORD during the synchronous call.
        unsafe {
            WinHttpSetOption(request.0, id, (&value as *const u32).cast(), std::mem::size_of::<u32>() as u32) != 0
        }
    }

    let ua = wide("MinioDropLink Link Check");
    let host = wide(&p.host);
    let get = wide("GET");
    let request_target = wide(p.request_target);
    let range = wide("Range: bytes=0-0\r\n");
    let flags = WINHTTP_FLAG_ESCAPE_DISABLE | WINHTTP_FLAG_ESCAPE_DISABLE_QUERY
        | if p.secure { WINHTTP_FLAG_SECURE } else { 0 };
    // Do not inherit system proxies, auto credentials, a referrer or cookies.
    // Only this saved template endpoint receives the original escaped URL.
    unsafe {
        let session = Handle::new(WinHttpOpen(ua.as_ptr(), WINHTTP_ACCESS_TYPE_NO_PROXY, null(), null(), 0))?;
        if WinHttpSetTimeouts(session.0, 1_800, 2_200, 1_800, 2_800) == 0
            || !option(&session, WINHTTP_OPTION_RECEIVE_RESPONSE_TIMEOUT, 3_500)
        {
            return None;
        }
        let connection = Handle::new(WinHttpConnect(session.0, host.as_ptr(), p.port, 0))?;
        let request = Handle::new(WinHttpOpenRequest(
            connection.0, get.as_ptr(), request_target.as_ptr(), null(), null(), null(),
            flags,
        ))?;
        let disabled = WINHTTP_DISABLE_AUTHENTICATION | WINHTTP_DISABLE_COOKIES
            | WINHTTP_DISABLE_REDIRECTS | WINHTTP_DISABLE_KEEP_ALIVE;
        if !option(&request, WINHTTP_OPTION_DISABLE_FEATURE, disabled)
            || !option(&request, WINHTTP_OPTION_MAX_RESPONSE_HEADER_SIZE, 32 * 1_024)
        {
            return None;
        }
        if WinHttpSendRequest(request.0, range.as_ptr(), (range.len() - 1) as u32, null(), 0, 0, 0) == 0
            || WinHttpReceiveResponse(request.0, null_mut()) == 0
        {
            return None;
        }
        let mut status: u32 = 0;
        let mut size = std::mem::size_of::<u32>() as u32;
        if WinHttpQueryHeaders(
            request.0, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER, null(),
            (&mut status as *mut u32).cast(), &mut size, null_mut(),
        ) == 0
        {
            return None;
        }
        let code=u16::try_from(status).ok().filter(|n| (100..=599).contains(n))?;
        let mut chars=[0u16;96];
        let mut bytes=std::mem::size_of_val(&chars) as u32;
        let valid_range=code==206&&WinHttpQueryHeaders(
            request.0, WINHTTP_QUERY_CONTENT_RANGE, null(), chars.as_mut_ptr().cast(), &mut bytes, null_mut(),
        )!=0&&bytes%2==0&&String::from_utf16(&chars[..(bytes as usize/2).min(chars.len())])
            .is_ok_and(|line|exact_first_byte_range(line.trim_end_matches('\0')));
        // No WinHttpReadData/drain: close immediately even if Range is ignored.
        Some((code,valid_range))
    }
}

#[cfg(not(windows))]
fn send_probe(p: &Prepared<'_>) -> Option<(u16,bool)> {
    let _ = (p.secure, &p.host, p.port, p.request_target);
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    const WEB: &str = "https://downloads.example.invalid:9443";
    const BUCKET: &str = "field-media";

    fn link(path: &str, date: &str, ttl: &str) -> String {
        format!(
            "{WEB}/{BUCKET}/{path}?response-content-type=video%2Fmp4&X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=synthetic%2F20261219%2Fus-east-1%2Fs3%2Faws4_request&X-Amz-Date={date}&X-Amz-Expires={ttl}&X-Amz-SignedHeaders=host&X-Amz-Signature={}",
            "a".repeat(64)
        )
    }

    #[cfg(windows)]
    #[test]
    #[ignore = "disposable Windows runner HTTP/HTTPS and certificate trust fixture"]
    fn windows_winhttp_loopback() {
        assert_eq!(std::env::var("GITHUB_ACTIONS").as_deref(),Ok("true"));
        assert_eq!(std::env::var("RUNNER_ENVIRONMENT").as_deref(),Ok("github-hosted"));
        let origin=std::env::var("MDL_LINK_HEALTH_TEST_ORIGIN").unwrap();
        let phase=std::env::var("MDL_LINK_HEALTH_TEST_PHASE").unwrap();
        let origin_prefix = match phase.as_str() {
            "plain-http" => "http://127.0.0.1:",
            "trusted" | "untrusted" => "https://127.0.0.1:",
            _ => panic!("Unexpected fixture phase"),
        };
        assert!(origin.strip_prefix(origin_prefix).and_then(|p|p.parse::<u16>().ok()).is_some_and(|p|p>1024));
        let at=parse_utc("20261219T040511Z").unwrap();
        let check_fixture=|path:&str| {
            let raw=link(path,"20261219T040510Z","3600").replacen(WEB,&origin,1);
            check_at(&raw,&origin,BUCKET,"surveys",None,true,at,send_probe).unwrap().probe
        };
        let initial=check_fixture("surveys/%E8%88%AA%E6%8B%8D%20%2B%20100%25.mp4");
        if phase=="untrusted" {
            assert_eq!((initial.status,initial.http_status),(ProbeStatus::Unavailable,None));
        } else {
            assert_eq!((initial.status,initial.http_status),(ProbeStatus::PartialContent,Some(206)));
            let redirect=check_fixture("surveys/redirect.mp4");
            assert_eq!((redirect.status,redirect.http_status),(ProbeStatus::RedirectNotFollowed,Some(302)));
        }
    }

    #[test]
    fn partial_is_confirmed_only_by_the_requested_range_header() {
        assert!(exact_first_byte_range("bytes 0-0/14"));
        for invalid in ["bytes 0-0/0","bytes 1-1/20","bytes 0-0/*","bytes 0-9/20","not bytes 0-0/20","bytes 0-0/1,2"] {
            assert!(!exact_first_byte_range(invalid));
        }
        assert_eq!(classify_http(206,false),ProbeStatus::OtherHttp);
        assert_eq!(classify_http(206,true),ProbeStatus::PartialContent);
        assert_eq!(classify_http(200,false),ProbeStatus::OkWithoutPartialContent);
    }
    #[test]
    fn local_clock_boundaries_and_real_gregorian_validation() {
        assert_eq!(parse_utc("19700101T000000Z"), Some(0));
        assert_eq!(parse_utc("20240229T120000Z"), Some(1_709_208_000));
        for invalid in ["19000229T000000Z", "21000229T000000Z", "20261232T000000Z",
                        "20260100T000000Z", "20261401T000000Z", "20261130T240000Z",
                        "20261130T006000Z", "20261130T000060Z", "20261130t000000z"] {
            assert_eq!(parse_utc(invalid), None, "{invalid}");
        }
        let raw = link("surveys/item.mp4", "20261219T040510Z", "60");
        let signed = parse_utc("20261219T040510Z").unwrap();
        for (now, time) in [
            (signed - 1, TimeStatus::NotYetValid), (signed, TimeStatus::Unexpired),
            (signed + 59, TimeStatus::Unexpired), (signed + 60, TimeStatus::Expired),
        ] {
            let r = check_at(&raw, WEB, BUCKET, "surveys", None, false, now, |_| panic!("offline"));
            let r = r.unwrap();
            assert_eq!(r.time_status, time);
            assert_eq!(r.expires_at_unix, signed + 60);
            assert_eq!(r.probe.status, ProbeStatus::NotRequested);
        }
        for invalid in ["0", "604801", "1e3", "-30", "+120", "1000000000000000000000000000000000"] {
            assert!(prepare(&link("surveys/item.mp4", "20261219T040510Z", invalid), WEB, BUCKET, "surveys", None).is_err());
        }
    }

    #[test]
    fn rejects_other_hosts_ports_buckets_prefixes_and_ambiguous_raw_paths() {
        let good = link("surveys/%E8%88%AA%E6%8B%8D%20%2B%20100%25.mp4", "20261219T040510Z", "3600");
        let p = prepare(&good, WEB, BUCKET, "surveys", Some("surveys/航拍 + 100%.mp4")).unwrap();
        assert_eq!(p.port, 9443);
        assert_eq!(p.host, "downloads.example.invalid");
        assert_eq!(p.request_target, &good[WEB.len()..]);
        for bad in [
            good.replace("downloads.example.invalid", "other.example.invalid"),
            good.replace("https://", "http://"),
            good.replace("downloads.example.invalid", "u@downloads.example.invalid"),
            good.replace("downloads.example.invalid", "@downloads.example.invalid"),
            good.replace("downloads.example.invalid", "downloads.example.invalid%2e"),
            good.replace(":9443", ""),
            good.replace("/field-media/", "/other-bucket/"),
            good.replace("/field-media/", "/%66ield-media/"),
            good.replace("/surveys/", "/surveys-other/"),
            good.replace("/surveys/", "/surveys/../surveys/"),
            good.replace("/surveys/", "/surveys/%2e%2E/surveys/"),
            good.replace("/surveys/", "/surveys/%252e%252e/surveys/"),
            good.replace("/surveys/", "/surveys/%2F/"),
            good.replace("/surveys/", "/surveys/%5c/"),
            good.replace("/surveys/", "/surveys/%0a/"),
            good.replace("/surveys/", "/surveys/..%20/"),
            good.replace("/surveys/", "/surveys/..%3b/"),
            good.replace("/surveys/", "/surveys//"),
            good.replace("/surveys/", "/surveys/%FF/"),
            format!("{good}#fragment"),
            format!("{good}\r\n"),
        ] {
            assert!(prepare(&bad, WEB, BUCKET, "surveys", None).is_err());
        }
        assert!(prepare(&good, WEB, BUCKET, "surveys", Some("surveys/another.mp4")).is_err());
        assert!(prepare(&good, WEB, BUCKET, "surveys/child", None).is_err());
    }

    #[test]
    fn http_is_only_allowed_for_the_matching_http_authority_and_object() {
        let raw = link("surveys/target.mp4", "20261219T040510Z", "3600");
        let origin = WEB.replacen("https://", "http://", 1);
        let raw_http = raw.replacen(WEB, &origin, 1);
        let object = Some("surveys/target.mp4");
        let now = parse_utc("20261219T040510Z").unwrap();
        let offline = check_at(&raw_http, &origin, BUCKET, "surveys", object, false, now, |_| panic!("must not probe")).unwrap();
        assert_eq!(offline.probe.status, ProbeStatus::NotRequested);
        let online = check_at(&raw_http, &origin, BUCKET, "surveys", object, true, now, |p| {
            assert!(!p.secure);
            assert_eq!(p.request_target, &raw_http[origin.len()..]);
            Some((206, true))
        }).unwrap();
        assert_eq!(online.probe.status, ProbeStatus::PartialContent);
        for (input, endpoint) in [
            (raw_http.as_str(), WEB),
            (raw.as_str(), origin.as_str()),
            (raw_http.as_str(), "http://downloads.example.invalid:80"),
        ] {
            assert!(matches!(
                check_at(input, endpoint, BUCKET, "surveys", object, true, now, |_| panic!("must not probe")),
                Err(LinkInputError::EndpointMismatch)
            ));
        }
        let default_port = "http://downloads.example.invalid";
        assert!(matches!(
            prepare(&raw_http.replacen(&origin, "http://downloads.example.invalid:80", 1),
                default_port, BUCKET, "surveys", object),
            Err(LinkInputError::EndpointMismatch)
        ));
        assert!(matches!(
            prepare(&raw_http, &origin, BUCKET, "surveys", Some("surveys/other.mp4")),
            Err(LinkInputError::ObjectMismatch)
        ));
        assert!(prepare(&raw, WEB, BUCKET, "surveys", object).unwrap().secure);
    }

    #[test]
    fn presigned_fields_cannot_be_ambiguous() {
        let raw = link("surveys/item.mp4", "20261219T040510Z", "3600");
        for bad in [
            format!("{raw}&X-Amz-Date=20261219T000000Z"),
            format!("{raw}&x-amz-date=20261219T000000Z"),
            format!("{raw}&X-Amz-%44ate=20261219T000000Z"),
            format!("{raw}&foo"),
            format!("{raw}&foo=%00"),
            raw.replace("X-Amz-Date", "x-amz-date"),
            raw.replace("X-Amz-Signature", "missing"),
            raw.replace("X-Amz-Credential", "missing"),
        ] {
            assert!(prepare(&bad, WEB, BUCKET, "surveys", None).is_err());
        }
    }

    #[test]
    fn only_explicit_in_window_compatible_probe_sees_input_and_http_is_separate() {
        let raw = link("surveys/item.mp4", "20261219T040510Z", "3600");
        let now = parse_utc("20261219T040510Z").unwrap();
        let done = check_at(&raw, WEB, BUCKET, "surveys", None, true, now + 3600, |_| panic!("expired"));
        assert_eq!(done.unwrap().probe.status, ProbeStatus::SkippedOutsideTimeWindow);
        let blocked = raw.replace("X-Amz-SignedHeaders=host", "X-Amz-SignedHeaders=host%3Brange");
        let done = check_at(&blocked, WEB, BUCKET, "surveys", None, true, now, |_| panic!("other headers"));
        assert_eq!(done.unwrap().probe.status, ProbeStatus::UnsupportedSignedHeaders);
        for (code, expectation) in [
            (206, ProbeStatus::PartialContent), (200, ProbeStatus::OkWithoutPartialContent),
            (301, ProbeStatus::RedirectNotFollowed), (403, ProbeStatus::AccessDenied),
            (404, ProbeStatus::NotFound), (416, ProbeStatus::RangeNotSatisfiable),
            (429, ProbeStatus::RateLimited), (503, ProbeStatus::ServerError),
        ] {
            let r = check_at(&raw, WEB, BUCKET, "surveys", None, true, now, |p| {
                assert_eq!(p.request_target, &raw[WEB.len()..]);
                Some((code,code==206))
            }).unwrap();
            assert_eq!(r.time_status, TimeStatus::Unexpired);
            assert_eq!(r.probe.status, expectation);
            assert_eq!(r.probe.http_status, Some(code));
            let json = serde_json::to_value(r).unwrap();
            assert_eq!(json["timeStatus"], "unexpired");
            assert_eq!(json["probe"]["httpStatus"], code);
            assert!(!json.to_string().contains("X-Amz"));
        }
    }
}
